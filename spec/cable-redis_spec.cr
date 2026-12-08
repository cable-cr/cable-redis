require "./spec_helper"

include RequestHelpers

describe Cable::RedisBackend do
  it "connects and publishes through Redis" do
    connect do |connection, socket|
      connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
      sleep 0.1
      json_message = %({"foo": "bar"})
      Cable.server.publish(channel: "chat_1", message: json_message)
      sleep 0.1

      socket.messages.should contain({"type" => "confirm_subscription", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
      socket.messages.should contain({"identifier" => {channel: "ChatChannel", room: "1"}.to_json, "message" => JSON.parse(%({"foo": "bar"}))}.to_json)
    end
  end

  # Reproduces the failure mode from cable-cr/cable#105 against a real Redis:
  # kill the subscribe-side TCP, wait for the reconnect loop to swap in a
  # fresh connection and replay subscriptions, then verify message dispatch
  # resumes. This test is timing-sensitive by nature — if it flakes, the
  # `sleep` after the kill needs to grow to comfortably exceed
  # Cable::RedisBackend::SUBSCRIBE_RECONNECT_BACKOFF + replay time.
  describe "subscribe-connection recovery (cable-cr/cable#105)" do
    it "resumes message dispatch after the pubsub TCP is killed" do
      connect do |connection, socket|
        connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
        sleep 0.1

        # Baseline: messages flow before the kill.
        Cable.server.publish(channel: "chat_1", message: %({"foo": "before-kill"}))
        sleep 0.2
        socket.messages.any?(&.includes?("before-kill")).should be_true

        # Kill all pubsub TCP connections from the Redis side. This is the same
        # signal as `redis-cli CLIENT KILL TYPE pubsub` and matches the
        # production reproduction in the issue.
        backend = Cable.server.backend.as(Cable::RedisBackend)
        killed = backend.publish_connection.run({"CLIENT", "KILL", "TYPE", "pubsub"})
        killed.to_s.to_i.should be > 0

        # Give the reconnect loop time to: notice the death, wait out the
        # backoff, build a fresh connection, and replay subscriptions onto it.
        sleep(Cable::RedisBackend::SUBSCRIBE_RECONNECT_BACKOFF + 1.5.seconds)

        # If recovery worked, a fresh publish flows through the new connection.
        Cable.server.publish(channel: "chat_1", message: %({"foo": "after-kill"}))
        sleep 0.5

        socket.messages.any?(&.includes?("after-kill")).should be_true
      end
    end

    # Exercises the harder failure mode: not just a clean socket drop, but the
    # entire backend being unreachable across multiple reconnect cycles. The
    # original PR only wrapped the pubsub block in a rescue; the
    # `Redis::Connection.new(...)` call on the reopen path was unprotected, so
    # the first DNS/connect failure during an outage crashed the subscribe
    # fiber and message dispatch never recovered, even after Redis came back.
    it "survives reopen failures and recovers when the backend comes back" do
      connect do |connection, socket|
        connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
        sleep 100.milliseconds

        Cable.server.publish(channel: "chat_1", message: %({"foo": "before-outage"}))
        sleep 200.milliseconds
        socket.messages.any?(&.includes?("before-outage")).should be_true

        real_url = Cable.settings.url

        # Point the reconnect target at a port nothing's listening on, then
        # kill the live pubsub socket. The next reopen will hit
        # Socket::ConnectError — the regression this spec guards.
        Cable.settings.url = "redis://127.0.0.1:1"

        backend = Cable.server.backend.as(Cable::RedisBackend)
        killed = backend.publish_connection.run({"CLIENT", "KILL", "TYPE", "pubsub"})
        killed.to_s.to_i.should be > 0

        # Sit in the failing-reopen state for a few backoff cycles. Before the
        # fix, the fiber would die on the first iteration here.
        sleep(Cable::RedisBackend::SUBSCRIBE_RECONNECT_BACKOFF * 3 + 500.milliseconds)

        # Bring the backend back by restoring the URL. The next iteration's
        # reopen should succeed and replay_tracked_subscriptions should
        # re-register chat_1.
        Cable.settings.url = real_url
        sleep(Cable::RedisBackend::SUBSCRIBE_RECONNECT_BACKOFF + 1.5.seconds)

        Cable.server.publish(channel: "chat_1", message: %({"foo": "after-recovery"}))
        sleep 500.milliseconds
        socket.messages.any?(&.includes?("after-recovery")).should be_true
      ensure
        Cable.settings.url = real_url if real_url
      end
    end

    # Cable.restart shuts the old server down and then builds a new one. If that
    # build raises while the backend is unreachable, nothing is subscribed once
    # it returns, and nothing triggers another restart.
    it "recovers when Cable.restart runs while the backend is unreachable" do
      real_url = Cable.settings.url
      begin
        Cable.settings.url = "redis://127.0.0.1:1"
        Cable.restart

        Cable.settings.url = real_url
        sleep(Cable::RedisBackend::SUBSCRIBE_RECONNECT_BACKOFF + 1.5.seconds)

        connect do |connection, socket|
          connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
          sleep 200.milliseconds

          Cable.server.publish(channel: "chat_1", message: %({"foo": "after-restart"}))
          sleep 500.milliseconds
          socket.messages.any?(&.includes?("after-restart")).should be_true
        end
      ensure
        Cable.settings.url = real_url
      end
    end

    # An error reply on the subscribe connection (here an ACL NOPERM for one
    # channel; on a managed Redis it could be a proxy or throttling error) used
    # to raise Redis::Error out of the subscribe fiber and end it, so nothing was
    # delivered again until a restart.
    it "keeps delivering after an error reply on the subscribe connection" do
      admin = Redis::Connection.new(URI.parse(Cable.settings.url))
      begin
        admin.run({"ACL", "SETUSER", "default", "resetchannels", "&chat_1", "&#{Cable::INTERNAL[:channel]}"})

        connect do |connection, socket|
          connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
          sleep 200.milliseconds

          # Redis refuses these channels, answering each SUBSCRIBE with an error.
          # Each error must not pause delivery, so this waits less than one backoff.
          %w[2 3 4].each do |room|
            connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: room}.to_json}.to_json)
          end
          sleep 300.milliseconds

          Cable.server.publish(channel: "chat_1", message: %({"foo": "after-error-reply"}))
          sleep 500.milliseconds
          socket.messages.any?(&.includes?("after-error-reply")).should be_true
        end
      ensure
        admin.run({"ACL", "SETUSER", "default", "allchannels"})
        admin.close
      end
    end

    it "delivers on a fresh server without a reconnect" do
      Cable.restart

      connect do |connection, socket|
        connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
        sleep 200.milliseconds

        Cable.server.publish(channel: "chat_1", message: %({"foo": "first-message"}))
        sleep 500.milliseconds
        socket.messages.any?(&.includes?("first-message")).should be_true
      end
    end

    it "reconnects when the subscribe connection goes silent without an error" do
      real_url = Cable.settings.url
      real_interval = Cable.settings.backend_ping_interval
      target = URI.parse(real_url)
      proxy = StallingProxy.new(target.host || "localhost", target.port || 6379)
      direct = Redis::Client.new(target)
      begin
        Cable.settings.url = "redis://127.0.0.1:#{proxy.port}"
        Cable.settings.backend_ping_interval = 200.milliseconds
        Cable.restart

        connect do |connection, socket|
          connection.receive({"command" => "subscribe", "identifier" => {channel: "ChatChannel", room: "1"}.to_json}.to_json)
          sleep 200.milliseconds
          direct.publish("chat_1", %({"foo": "before-stall"}))
          sleep 200.milliseconds
          socket.messages.any?(&.includes?("before-stall")).should be_true

          # The connection stays open but nothing gets through, and no error is raised.
          proxy.stall!
          direct.publish("chat_1", %({"foo": "during-stall"}))

          # Silence limit (3 x 200ms), one watchdog tick, the reconnect backoff, replay.
          sleep(Cable::RedisBackend::SUBSCRIBE_RECONNECT_BACKOFF + 1.5.seconds)

          direct.publish("chat_1", %({"foo": "after-stall"}))
          sleep 500.milliseconds
          socket.messages.any?(&.includes?("during-stall")).should be_false
          socket.messages.any?(&.includes?("after-stall")).should be_true
        end
      ensure
        Cable.settings.url = real_url
        Cable.settings.backend_ping_interval = real_interval
        direct.close
        proxy.close
        Cable.restart
      end
    end
  end
end

# Forwards TCP to Redis. stall! freezes every connection open at that moment:
# bytes are read and dropped, and nothing is closed. New connections work.
private class StallingProxy
  getter port : Int32
  @generation = 0

  def initialize(@host : String, @target_port : Int32)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn { accept_loop }
  end

  def stall!
    @generation += 1
  end

  def close
    @server.close
  end

  private def accept_loop
    while client = @server.accept?
      upstream = TCPSocket.new(@host, @target_port)
      generation = @generation
      spawn { pipe(client, upstream, generation) }
      spawn { pipe(upstream, client, generation) }
    end
  end

  private def pipe(from : TCPSocket, to : TCPSocket, generation : Int32)
    buffer = Bytes.new(4096)
    while (count = from.read(buffer)) > 0
      next unless generation == @generation
      to.write(buffer[0, count])
      to.flush
    end
  rescue IO::Error
  ensure
    from.close rescue nil
    to.close rescue nil
  end
end

private class ChatChannel < Cable::Channel
  def subscribed
    stream_from "chat_#{params["room"]}"
  end

  def receive(message)
  end

  def perform(action, action_params)
  end

  def unsubscribed
  end
end

private class ConnectionTest < Cable::Connection
  identified_by :identifier

  def connect
    if tk = token
      self.identifier = tk
    end
  end

  def broadcast_to(channel, message)
  end
end

def connect(&)
  socket = DummySocket.new(IO::Memory.new)
  connection = ConnectionTest.new(builds_request(token: "test-token"), socket)

  yield connection, socket

  connection.close
  socket.close
end
