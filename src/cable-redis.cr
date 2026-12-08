require "redis"
require "socket"

module Cable
  class RedisBackend < Cable::BackendCore
    VERSION = "0.1.0"

    # How long to wait before reconnecting the subscribe connection after
    # the pubsub block loop crashes (see cable-cr/cable#105).
    SUBSCRIBE_RECONNECT_BACKOFF = 1.second

    # How many ping intervals the subscribe connection may go without receiving
    # anything before the watchdog treats it as dead.
    SUBSCRIBE_SILENCE_LIMIT = 3

    # Time.monotonic is deprecated from Crystal 1.19 in favour of Time.instant.
    {% if compare_versions(Crystal::VERSION, "1.19.0") >= 0 %}
      alias MonotonicTime = Time::Instant

      def self.now : MonotonicTime
        Time.instant
      end
    {% else %}
      alias MonotonicTime = Time::Span

      def self.now : MonotonicTime
        Time.monotonic
      end
    {% end %}

    register "redis"  # redis://
    register "rediss" # rediss://

    # connection management
    #
    # Lazy, so a backend can be built while Redis is down. Cable.restart has
    # already shut the old server down by the time it builds this one, so a
    # raise here would leave nothing subscribed once Redis returns.
    #
    # The mutex matters: connecting yields, so without it the subscribe fiber and
    # the first client each open a connection, and subscriptions land on one the
    # read loop isn't reading.
    @redis_subscribe : Redis::Connection?
    @redis_publish : Redis::Client?
    @connection_mutex = Mutex.new

    def redis_subscribe : Redis::Connection
      @connection_mutex.synchronize do
        @redis_subscribe ||= Redis::Connection.new(URI.parse(Cable.settings.url))
      end
    end

    def redis_publish : Redis::Client
      @connection_mutex.synchronize do
        @redis_publish ||= Redis::Client.new(URI.parse(Cable.settings.url))
      end
    end

    # Tracks every stream identifier we have an active SUBSCRIBE on, so that
    # if the underlying TCP dies we can replay the subscriptions onto a fresh
    # connection (see cable-cr/cable#105). The internal control channel passed
    # to open_subscribe_connection is excluded — it's re-subscribed implicitly
    # when the reconnect loop re-enters the pubsub block.
    @subscribed_channels = Set(String).new
    @subscribed_channels_mutex = Mutex.new

    # Set when the backend is being torn down. The reconnect loop checks this
    # so a clean shutdown does not get interpreted as a transient failure.
    @shutting_down : Bool = false

    # The subscribe watchdog. A connection can stay open at the TCP level, and
    # keep answering keepalives, while nothing is delivered on it any more (seen
    # behind ElastiCache Serverless's endpoint). No error is ever raised, so the
    # reconnect loop never runs. The watchdog publishes a probe every
    # backend_ping_interval and reconnects when nothing has arrived for
    # SUBSCRIBE_SILENCE_LIMIT intervals.
    @last_received_at : MonotonicTime = RedisBackend.now
    @watchdog_started : Bool = false
    @probe_pending : Bool = false
    @probe_connection : Redis::Connection?

    # connection management
    def subscribe_connection : Redis::Connection
      redis_subscribe
    end

    def publish_connection : Redis::Client
      redis_publish
    end

    def close_subscribe_connection
      @shutting_down = true
      reset_probe_connection
      @redis_subscribe.try do |connection|
        connection.unsubscribe
        connection.close
      end
    rescue IO::Error
      # connection was already torn down
    end

    def close_publish_connection
      @redis_publish.try(&.close)
    rescue IO::Error
      # connection was already torn down
    end

    # internal pub/sub
    #
    # The pubsub block loop is wrapped in a reconnect cycle so that a transient
    # backend death (Redis restart, network blip, idle reap) does not permanently
    # kill message dispatch — see cable-cr/cable#105.
    def open_subscribe_connection(channel)
      start_watchdog
      resume = false
      loop do
        begin
          if resume
            # Pick up reading where the error reply left off. Nothing is sent,
            # so this can't loop on a command the server keeps refusing.
            resume = false
            subscription = Redis::Subscription.new(redis_subscribe)
            dispatch(subscription)
            subscription.call
          else
            # Replay any tracked subscriptions onto the (possibly fresh) connection
            # once the pubsub block has actually entered subscribe mode. The spawned
            # fiber runs while the main fiber is blocked waiting for messages.
            spawn(name: "Cable::RedisBackend - replay subscriptions") { replay_tracked_subscriptions }
            @last_received_at = RedisBackend.now
            redis_subscribe.subscribe(channel) { |subscription| dispatch(subscription) }
          end
          # Falling through here means the subscribe block returned without
          # raising. jgaskins/redis exits its read loop cleanly when `read?`
          # returns nil — which is what `CLIENT KILL TYPE pubsub` and other
          # server-side disconnects look like — so we must treat a clean
          # return as a reconnect signal, not as success.
        rescue e : Redis::Error
          # An error reply (an ACL refusal, or a proxy or throttling error on a
          # managed Redis) answers one command; the connection is still good.
          # Keep reading on it, so a refused channel can't stop delivery for
          # every other channel on this connection.
          Cable::Logger.error(exception: e) { "Cable::RedisBackend subscribe connection got an error reply" }
          Cable.settings.on_error.call(e, "Cable::RedisBackend#open_subscribe_connection (error reply)", nil)
          break if @shutting_down
          resume = true
          next
        rescue e : IO::Error | Socket::Error
          Cable::Logger.error(exception: e) { "Cable::RedisBackend subscribe loop crashed" }
          Cable.settings.on_error.call(e, "Cable::RedisBackend#open_subscribe_connection (reconnecting)", nil)
        end

        break if @shutting_down
        Cable::Logger.warn { "Cable::RedisBackend subscribe disconnected; reconnecting in #{SUBSCRIBE_RECONNECT_BACKOFF.total_seconds}s" }
        sleep SUBSCRIBE_RECONNECT_BACKOFF
        break if @shutting_down

        begin
          @redis_subscribe = Redis::Connection.new(URI.parse(Cable.settings.url))
        rescue e : IO::Error | Socket::Error
          # Backend is still unreachable (DNS unresolvable, TCP refused,
          # network down, etc.). Leave the dead @redis_subscribe in place;
          # the next loop iteration's `.subscribe` call will raise IO::Error
          # immediately, get caught by the outer rescue, and we'll back off
          # and retry the open here. on_error is intentionally NOT invoked
          # for reopen failures — during a multi-second outage this loop
          # ticks once per second and would flood error trackers.
          Cable::Logger.warn(exception: e) { "Cable::RedisBackend reopen failed; will retry after backoff" }
        end
      end
    end

    # external pub/sub
    def publish_message(stream_identifier : String, message : String)
      redis_publish.publish(stream_identifier, message)
    end

    # channel management
    def subscribe(stream_identifier : String)
      @subscribed_channels_mutex.synchronize { @subscribed_channels << stream_identifier }
      redis_subscribe.subscribe(stream_identifier)
    rescue e : IO::Error
      # The connection is dead — the recovery loop in open_subscribe_connection
      # will replay this subscription when it reconnects.
      Cable::Logger.error(exception: e) { "Cable::RedisBackend subscribe(#{stream_identifier}) failed; will be replayed after reconnect" }
    end

    def unsubscribe(stream_identifier : String)
      @subscribed_channels_mutex.synchronize { @subscribed_channels.delete(stream_identifier) }
      redis_subscribe.unsubscribe(stream_identifier)
    rescue e : IO::Error
      # Connection died before we could send UNSUBSCRIBE — the channel has been
      # removed from the replay set so the next reconnect will not resubscribe.
      Cable::Logger.error(exception: e) { "Cable::RedisBackend unsubscribe(#{stream_identifier}) failed" }
    end

    # ping/pong

    # since @server.redis_subscribe connection is called on a block loop
    # we basically cannot call ping outside of the block
    # instead, we just spin up another new redis connection
    # then publish a special channel/message broadcast
    # the @server.redis_subscribe picks up this special combination
    # and calls ping on the block loop for us
    def ping_subscribe_connection
      Cable.server.publish(Cable::INTERNAL[:channel], "ping")
    end

    def ping_publish_connection
      result = redis_publish.run({"ping"})
      Cable::Logger.debug { "Cable::BackendPinger.ping_publish_connection -> #{result}" }
    end

    private def dispatch(subscription : Redis::Subscription)
      subscription.on_message do |sub_channel, message|
        @last_received_at = RedisBackend.now
        if sub_channel == Cable::INTERNAL[:channel] && message == "ping"
          Cable::Logger.debug { "Cable::Server#subscribe -> PONG" }
        elsif sub_channel == Cable::INTERNAL[:channel] && message == "debug"
          Cable.server.debug
        else
          Cable.server.fiber_channel.send({sub_channel, message})
          Cable::Logger.debug { "Cable::Server#subscribe channel:#{sub_channel} message:#{message}" }
        end
      end
    end

    private def start_watchdog
      return if @watchdog_started
      @watchdog_started = true
      spawn(name: "Cable::RedisBackend - subscribe watchdog") do
        until @shutting_down
          sleep Cable.settings.backend_ping_interval
          break if @shutting_down
          check_subscribe_connection
        end
      end
    end

    private def check_subscribe_connection
      silent_for = RedisBackend.now - @last_received_at
      if silent_for > Cable.settings.backend_ping_interval * SUBSCRIBE_SILENCE_LIMIT
        Cable::Logger.warn { "Cable::RedisBackend subscribe connection silent for #{silent_for.total_seconds.round(1)}s; reconnecting" }
        @last_received_at = RedisBackend.now
        # Closing the socket makes the blocked read fail, which sends the
        # subscribe loop down its normal reconnect path.
        @redis_subscribe.try(&.close)
        reset_probe_connection
      end
      probe_subscribe_connection
    end

    # On its own connection and in its own fiber: a publish that hangs on a dead
    # connection can't stop the silence check, and closing that connection on a
    # reconnect frees it.
    private def probe_subscribe_connection
      return if @probe_pending
      @probe_pending = true
      spawn(name: "Cable::RedisBackend - subscribe probe") do
        connection = @probe_connection ||= Redis::Connection.new(URI.parse(Cable.settings.url))
        connection.publish(Cable::INTERNAL[:channel], "ping")
      rescue e : IO::Error | Socket::Error | Redis::Error
        Cable::Logger.debug { "Cable::RedisBackend subscribe probe failed: #{e.message}" }
        reset_probe_connection
      ensure
        @probe_pending = false
      end
    end

    private def reset_probe_connection
      @probe_connection.try(&.close)
      @probe_connection = nil
    end

    private def replay_tracked_subscriptions
      channels_to_replay = @subscribed_channels_mutex.synchronize { @subscribed_channels.dup }
      channels_to_replay.each do |id|
        redis_subscribe.subscribe(id)
      rescue e : IO::Error
        # The next reconnect iteration will retry from the tracked set.
        Cable::Logger.error(exception: e) { "Cable::RedisBackend channel replay failed for #{id}" }
      end
    end
  end
end
