# frozen_string_literal: true

require "spec_helper"
require "socket"

RSpec.describe Sprites::WebSocketConnection do
  def connect_pair(valid_accept: true, extra_headers: {}, url: nil, request_sink: nil, **connection_options)
    client_socket, server_socket = Socket.pair(:UNIX, :STREAM, 0)
    connection = described_class.new(
      url || "ws://example.test/v1/sprites/demo/exec",
      timeout: 1,
      **connection_options
    )
    allow(connection).to receive(:create_socket).and_return(client_socket)
    server_thread = Thread.new do
      request = read_headers(server_socket)
      request_sink << request if request_sink
      key = request[/^Sec-WebSocket-Key:\s*(.+)\r$/i, 1]
      accept = Base64.strict_encode64(
        Digest::SHA1.digest("#{key}#{described_class::WEBSOCKET_GUID}")
      )
      accept = "invalid" unless valid_accept
      headers = {
        "Upgrade" => "websocket",
        "Connection" => "keep-alive, Upgrade",
        "Sec-WebSocket-Accept" => accept
      }.merge(extra_headers)
      response = +"HTTP/1.1 101 Switching Protocols\r\n"
      headers.each { |name, value| response << "#{name}: #{value}\r\n" }
      response << "\r\n"
      server_socket.write(response)
    end
    connection.connect!
    server_thread.join
    [connection, server_socket]
  rescue StandardError
    server_thread&.join
    client_socket&.close unless client_socket&.closed?
    server_socket&.close unless server_socket&.closed?
    raise
  end

  def read_headers(socket)
    buffer = +""
    buffer << socket.readpartial(1024) until buffer.include?("\r\n\r\n")
    buffer
  end

  def server_frame(opcode, payload = "", fin: true, masked: false, declared_length: nil)
    payload = payload.b
    first = (fin ? 0x80 : 0) | opcode
    length = declared_length || payload.bytesize
    mask_bit = masked ? 0x80 : 0
    header = +[first].pack("C")
    if length < 126
      header << [mask_bit | length].pack("C")
    elsif length < 65_536
      header << [mask_bit | 126, length].pack("Cn")
    else
      header << [mask_bit | 127, length].pack("CQ>")
    end
    return header if declared_length

    if masked
      key = "mask"
      encoded = payload.bytes.each_with_index.map { |byte, index| byte ^ key.getbyte(index & 3) }.pack("C*")
      header << key << encoded
    else
      header << payload
    end
    header
  end

  def read_client_frame(socket)
    first, second = socket.read(2).unpack("CC")
    length = second & 0x7F
    length = socket.read(2).unpack1("n") if length == 126
    length = socket.read(8).unpack1("Q>") if length == 127
    key = socket.read(4)
    payload = socket.read(length)
    decoded = payload.bytes.each_with_index.map { |byte, index| byte ^ key.getbyte(index & 3) }.pack("C*")
    [first & 0x0F, decoded]
  end

  it "validates the RFC 6455 handshake and parses capabilities case-insensitively" do
    connection, server = connect_pair(
      extra_headers: { "X-Sprite-Capabilities" => "signal, resize" }
    )

    expect(connection.capabilities).to eq("signal" => true, "resize" => true)
    expect(connection.response_headers["upgrade"]).to eq("websocket")
  ensure
    connection&.close
    server&.close
  end

  it "rejects an invalid Sec-WebSocket-Accept instead of accepting any 101 response" do
    expect { connect_pair(valid_accept: false) }
      .to raise_error(Sprites::Error, /invalid Sec-WebSocket-Accept/)
  end

  it "includes a non-default port in Host and rejects header injection or reserved overrides" do
    requests = Queue.new
    connection, server = connect_pair(
      url: "ws://example.test:8443/v1/sprites/demo/exec",
      request_sink: requests
    )

    expect(requests.pop).to include("Host: example.test:8443\r\n")
    expect {
      described_class.new("ws://example.test", headers: { "X-Test" => "ok\r\nInjected: yes" })
    }.to raise_error(ArgumentError, /header value/)
    expect {
      described_class.new("ws://example.test", headers: { "Host" => "other.test" })
    }.to raise_error(ArgumentError, /reserved/)
  ensure
    connection&.close
    server&.close
  end

  it "sends a masked close frame before closing the socket" do
    connection, server = connect_pair

    connection.close
    opcode, payload = read_client_frame(server)

    expect(opcode).to eq(0x08)
    expect(payload.unpack1("n")).to eq(1000)
    expect(connection).to be_closed
  ensure
    connection&.close
    server&.close
  end

  it "assembles fragmented messages and answers ping without recursion" do
    connection, server = connect_pair
    server.write(server_frame(0x01, "hel", fin: false))
    server.write(server_frame(0x09, "ping"))
    server.write(server_frame(0x00, "lo"))

    expect(connection.read_message).to eq([:text, "hello"])
    expect(read_client_frame(server)).to eq([0x0A, "ping"])
  ensure
    connection&.close
    server&.close
  end

  it "keeps a connection alive when the peer answers the client ping" do
    connection, server = connect_pair(ping_interval: 0.01, pong_wait: 0.08)
    reader = Thread.new { connection.read_message }

    opcode, payload = read_client_frame(server)
    expect(opcode).to eq(0x09)
    server.write(server_frame(0x0A, payload))
    sleep(0.02)

    expect(connection).not_to be_closed
  ensure
    connection&.close
    reader&.join(0.2)
    server&.close
  end

  it "bounds a half-open connection and wakes a blocked reader when pong is missing" do
    connection, server = connect_pair(ping_interval: 0.01, pong_wait: 0.03)
    reader = Thread.new { connection.read_message }

    expect(read_client_frame(server).first).to eq(0x09)
    expect(reader.join(0.3)).to eq(reader)
    expect(reader.value).to be_nil
    expect(connection).to be_closed
  ensure
    connection&.close
    reader&.join(0.2)
    server&.close
  end

  it "stops its keepalive thread when closed" do
    connection, server = connect_pair(ping_interval: 1, pong_wait: 1)
    keepalive = connection.instance_variable_get(:@keepalive_thread)

    connection.close

    expect(keepalive).not_to be_alive
  ensure
    connection&.close
    server&.close
  end

  it "rejects masked server frames and oversized declared payloads before allocation" do
    connection, server = connect_pair
    server.write(server_frame(0x02, "bad", masked: true))
    expect { connection.read_message }.to raise_error(Sprites::Error, /must not be masked/)
    connection.close
    server.close

    connection, server = connect_pair
    server.write(
      server_frame(
        0x02,
        declared_length: described_class::MAX_FRAME_PAYLOAD_BYTES + 1
      )
    )
    expect { connection.read_message }.to raise_error(Sprites::Error, /exceeds/)
  ensure
    connection&.close
    server&.close
  end

  it "validates close payloads and can close safely before connect" do
    expect { described_class.new("ws://example.test").close }.not_to raise_error

    connection, server = connect_pair
    expect { connection.write_close(1005) }.to raise_error(ArgumentError, /close code/)
    expect { connection.write_close(1000, "x" * 124) }
      .to raise_error(ArgumentError, /exceeds/)

    server.write(server_frame(0x08, "\x00".b))
    expect { connection.read_message }
      .to raise_error(Sprites::Error, /close payload length/)
    expect(connection).to be_closed
  ensure
    connection&.close
    server&.close
  end

  it "raises WebSocketHandshakeError on non-101 upgrade response" do
    client_socket, server_socket = Socket.pair(:UNIX, :STREAM, 0)
    connection = described_class.new("ws://example.test/v1/sprites/demo/exec", timeout: 1)
    allow(connection).to receive(:create_socket).and_return(client_socket)
    server_thread = Thread.new do
      read_headers(server_socket)
      server_socket.write("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n")
    end

    expect { connection.connect! }.to raise_error(Sprites::WebSocketHandshakeError) { |err|
      expect(err).to be_a(Sprites::Error)
      expect(err.status_code).to eq(503)
      expect(err.message).to eq("WebSocket handshake failed (HTTP 503)")
    }
  ensure
    server_thread&.join(1)
    connection&.close
    client_socket&.close unless client_socket&.closed?
    server_socket&.close unless server_socket&.closed?
  end

  it "normalizes Socket.tcp timeout errors to Net::OpenTimeout with cause preserved" do
    connection = described_class.new("ws://example.test/v1/sprites/demo/exec", timeout: 0.5)
    allow(Socket).to receive(:tcp).and_raise(IO::TimeoutError, "Connect timeout")

    error = nil
    expect { connection.connect! }.to raise_error(Net::OpenTimeout) { |raised| error = raised }
    expect(error.cause).to be_a(IO::TimeoutError)
    expect(error.message).to include("Failed to open TCP connection to example.test:80")
  ensure
    connection&.close
  end

  it "closes underlying TCP socket when TLS handshake fails during create_socket" do
    server = TCPServer.new("127.0.0.1", 0)
    tcp_socket = TCPSocket.new("127.0.0.1", server.local_address.ip_port)
    connection = described_class.new("wss://example.test/v1/sprites/demo/exec", timeout: 0.5)
    allow(Socket).to receive(:tcp).and_return(tcp_socket)
    allow(connection).to receive(:connect_ssl).and_raise(Net::OpenTimeout, "WebSocket TLS handshake timed out")

    expect { connection.connect! }.to raise_error(Net::OpenTimeout, /TLS handshake timed out/)
    expect(tcp_socket).to be_closed
  ensure
    connection&.close
    tcp_socket&.close unless tcp_socket&.closed?
    server&.close unless server&.closed?
  end

  it "enforces one shared connect deadline across create_socket and perform_handshake" do
    client_socket, server_socket = Socket.pair(:UNIX, :STREAM, 0)
    connection = described_class.new("ws://example.test/v1/sprites/demo/exec", timeout: 0.08)
    allow(connection).to receive(:create_socket) do |deadline:|
      expect(deadline).to be_a(Float)
      sleep 0.1
      client_socket
    end

    expect { connection.connect! }.to raise_error(Net::OpenTimeout, /WebSocket connection timed out/)
    expect(server_socket.read_nonblock(16, exception: false)).to be_nil
  ensure
    connection&.close
    client_socket&.close unless client_socket&.closed?
    server_socket&.close unless server_socket&.closed?
  end

  it "wraps non-timeout TLS handshake failures in ConnectionSetupError and closes the TCP socket" do
    server = TCPServer.new("127.0.0.1", 0)
    tcp_socket = TCPSocket.new("127.0.0.1", server.local_address.ip_port)
    connection = described_class.new("wss://example.test/v1/sprites/demo/exec", timeout: 0.5)
    root = OpenSSL::SSL::SSLError.new("SSL_connect syscall returned=5")
    allow(Socket).to receive(:tcp).and_return(tcp_socket)
    allow(connection).to receive(:connect_ssl).and_raise(root)

    error = nil
    expect { connection.connect! }.to raise_error(Sprites::ConnectionSetupError) { |raised| error = raised }
    expect(error.phase).to eq(:tls_handshake)
    expect(error.cause).to equal(root)
    expect(tcp_socket).to be_closed
  ensure
    connection&.close
    tcp_socket&.close unless tcp_socket&.closed?
    server&.close unless server&.closed?
  end

  it "records close code and reason even when echoing the close frame fails with EPIPE" do
    connection, server = connect_pair
    allow(connection).to receive(:write_frame).and_raise(Errno::EPIPE, "Broken pipe")
    server.write(server_frame(0x08, [1001].pack("n") + "going away"))

    expect(connection.read_message).to eq([:close, [1001].pack("n") + "going away"])
    expect(connection.close_code).to eq(1001)
    expect(connection.close_reason).to eq("going away")
    expect(connection).to be_closed
    expect(connection.closed_locally?).to be false
  ensure
    connection&.close
    server&.close
  end

  it "records last_error when keepalive pong times out or ping write times out" do
    connection, server = connect_pair(ping_interval: 0.01, pong_wait: 0.03)
    reader = Thread.new { connection.read_message }
    expect(read_client_frame(server).first).to eq(0x09)
    expect(reader.join(0.3)).to eq(reader)
    expect(connection.last_error).to be_a(Net::ReadTimeout)
    expect(connection.last_error.message).to include("keepalive pong timed out")
    expect(connection).to be_closed
    server.close

    connection2, server2 = connect_pair(ping_interval: 0.01, pong_wait: 0.5)
    allow(connection2).to receive(:write_ping).and_raise(Net::WriteTimeout, "ping write timed out")
    reader2 = Thread.new { connection2.read_message }
    expect(reader2.join(0.3)).to eq(reader2)
    expect(connection2.last_error).to be_a(Net::WriteTimeout)
    expect(connection2).to be_closed
  ensure
    connection&.close
    server&.close unless server&.closed?
    connection2&.close
    server2&.close unless server2&.closed?
  end

  it "closes within bounded time and stops keepalive even when sending the close frame stalls" do
    connection, server = connect_pair(ping_interval: 1, pong_wait: 1)
    keepalive = connection.instance_variable_get(:@keepalive_thread)
    allow(connection).to receive(:write_frame_unlocked).and_raise(Net::WriteTimeout, "close frame timed out")

    expect { connection.close }.not_to raise_error
    expect(connection).to be_closed
    expect(connection.closed_locally?).to be true
    expect(keepalive).not_to be_alive
  ensure
    connection&.close
    server&.close
  end
end

RSpec.describe Sprites::WsAdapter do
  it "does not silently accept a control message after close" do
    connection = instance_double(Sprites::WebSocketConnection, close: nil)
    adapter = described_class.new(connection, false)
    adapter.close
    expect(connection).not_to receive(:write_text)

    expect { adapter.write_control(type: "signal", signal: "KILL") }
      .to raise_error(Sprites::Error, "websocket is closed")
  end

  it "encodes UTF-8 stream payloads as binary without raising Encoding::CompatibilityError" do
    connection = instance_double(Sprites::WebSocketConnection, write_binary: nil)
    adapter = described_class.new(connection, false)

    adapter.write_stream(Sprites::STREAM_STDIN, "中文测试".dup.force_encoding(Encoding::UTF_8))

    expect(connection).to have_received(:write_binary).with("\x00".b + "中文测试".b)
  end
end
