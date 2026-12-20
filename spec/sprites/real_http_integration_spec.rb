# frozen_string_literal: true

require "spec_helper"
require "socket"

RSpec.describe "Ruby 4 real HTTP transport integration" do
  class ScriptedHTTPServer
    attr_reader :port, :request_line, :headers, :body

    def initialize(&handler)
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.local_address.ip_port
      @thread = Thread.new do
        socket = @server.accept
        @socket = socket
        @request_line, @headers, @body = read_request(socket)
        handler.call(socket, self)
      rescue IOError, Errno::EBADF
        nil
      ensure
        socket&.close unless socket&.closed?
      end
      @thread.report_on_exception = false
    end

    def join
      @thread.value
    end

    def close
      @socket&.close unless @socket&.closed?
      @server.close unless @server.closed?
      @thread.join(1)
      @thread.kill if @thread.alive?
      @thread.join
    rescue IOError, SystemCallError
      nil
    end

    private

    def read_request(socket)
      request_line = socket.gets&.strip
      headers = {}
      while (line = socket.gets)
        break if line == "\r\n"

        name, value = line.split(":", 2)
        headers[name.downcase] = value.to_s.strip
      end
      length = headers.fetch("content-length", "0").to_i
      body = length.positive? ? socket.read(length) : +""
      [request_line, headers, body]
    end
  end

  # allow_net_connect! 仍会经过 WebMock adapter，并重分块/缓冲 Net::HTTP body；
  # 这里验证的正是原生 transport 行为，因此测试期间完全卸载 adapter。
  before { WebMock.disable! }
  after do
    WebMock.enable!
    WebMock.disable_net_connect!
  end

  it "uses two real keep-alive sockets concurrently and enforces the configured cap" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    state = { active: 0, peak: 0, completed: 0 }
    mutex = Mutex.new
    handlers = []
    acceptor = Thread.new do
      2.times do
        socket = server.accept
        handlers << Thread.new do
          loop do
            request_line = socket.gets
            break unless request_line

            while (header_line = socket.gets)
              break if header_line == "\r\n"
            end
            mutex.synchronize do
              state[:active] += 1
              state[:peak] = [state[:peak], state[:active]].max
            end
            sleep 0.03
            socket.write(
              "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n" \
              "Connection: keep-alive\r\n\r\nok"
            )
            mutex.synchronize do
              state[:active] -= 1
              state[:completed] += 1
            end
          end
        ensure
          socket.close unless socket.closed?
        end
        handlers.last.report_on_exception = false
      end
      handlers.each(&:join)
    rescue IOError, Errno::EBADF
      nil
    end
    acceptor.report_on_exception = false
    base_url = "http://127.0.0.1:#{port}"
    transport = Sprites::HTTPTransport.new(base_url:, max_connections: 2)
    uri = URI("#{base_url}/v1/sprites")
    gate = Queue.new
    workers = 4.times.map do
      Thread.new do
        gate.pop
        transport.request(uri, Net::HTTP::Get.new(uri)).body
      end
    end
    4.times { gate << true }

    expect(workers.map(&:value)).to eq(["ok"] * 4)
    expect(state).to include(peak: 2, completed: 4)
    expect(transport.connection_count).to eq(2)
  ensure
    transport&.close
    server&.close
    acceptor&.join(1)
    acceptor&.kill if acceptor&.alive?
    handlers&.each { |thread| thread.kill if thread.alive? }
    handlers&.each(&:join)
  end

  it "parses real chunked HTTP exec frames without losing delivered boundaries" do
    server = ScriptedHTTPServer.new do |socket, _|
      socket.write(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" \
        "Connection: close\r\n\r\n"
      )
      ["\x01out".b, "\x02err".b, "\x03\x00".b].each do |frame|
        socket.write("#{frame.bytesize.to_s(16)}\r\n#{frame}\r\n")
        socket.flush
      end
      socket.write("0\r\n\r\n")
    end
    client = Sprites::Client.new(
      "token",
      base_url: "http://127.0.0.1:#{server.port}",
      max_http_connections: 1
    )

    result = client.exec_file_http("demo/name", "cat", input: "hello")
    server.join

    expect(result.to_h).to eq(stdout: "out", stderr: "err", exit_code: 0)
    expect(server.request_line).to start_with("POST /v1/sprites/demo%2Fname/exec?")
    expect(server.body).to eq("hello")
  ensure
    client&.close
    server&.close
  end

  it "returns a real NDJSON stream after headers and releases it after incremental consumption" do
    release = Queue.new
    server = ScriptedHTTPServer.new do |socket, _|
      socket.write(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" \
        "Content-Type: application/x-ndjson\r\nConnection: close\r\n\r\n"
      )
      first = "{\"type\":\"info\"}\n"
      socket.write("#{first.bytesize.to_s(16)}\r\n#{first}\r\n")
      socket.flush
      release.pop
      last = "{\"type\":\"complete\"}\n"
      socket.write("#{last.bytesize.to_s(16)}\r\n#{last}\r\n0\r\n\r\n")
    end
    client = Sprites::Client.new(
      "token",
      base_url: "http://127.0.0.1:#{server.port}"
    )

    stream = client.create_checkpoint("demo")
    expect(client.open_connection_count).to eq(1)
    expect(stream.next_message.type).to eq("info")
    release << true
    expect(stream.next_message.type).to eq("complete")
    expect(stream.next_message).to be_nil
    stream.close

    expect(client.open_connection_count).to eq(0)
  ensure
    release << true if release
    stream&.close
    client&.close
    server&.close
  end

  it "drops inherited keep-alive descriptors in a forked Puma worker without touching the parent pool" do
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    release = Queue.new
    server = ScriptedHTTPServer.new do |socket, _|
      socket.write(
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n" \
        "Connection: keep-alive\r\n\r\nok"
      )
      socket.flush
      release.pop
    end
    base_url = "http://127.0.0.1:#{server.port}"
    transport = Sprites::HTTPTransport.new(base_url:, max_connections: 1)
    uri = URI("#{base_url}/v1/sprites")
    expect(transport.request(uri, Net::HTTP::Get.new(uri)).body).to eq("ok")
    expect(transport.connection_count).to eq(1)
    reader, writer = IO.pipe

    pid = fork do
      reader.close
      writer.write(transport.connection_count.to_s)
      writer.close
      transport.close
      exit! 0
    end
    writer.close
    child_count = reader.read
    Process.wait(pid)
    pid = nil

    expect(child_count).to eq("0")
    expect(transport.connection_count).to eq(1)
  ensure
    reader&.close
    writer&.close
    Process.wait(pid) if pid
    transport&.close
    release << true if release
    server&.close
  end

  it "enforces per-request open_timeout on new HTTPTransport connections against a silent TLS listener" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    accepted = []
    acceptor = Thread.new do
      loop do
        accepted << server.accept
      end
    rescue IOError, Errno::EBADF
      nil
    end
    acceptor.report_on_exception = false

    transport = Sprites::HTTPTransport.new(base_url: "https://127.0.0.1:#{port}", timeout: 30)
    uri = URI("https://127.0.0.1:#{port}/v1/sprites")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    expect {
      transport.request(uri, Net::HTTP::Get.new(uri), read_timeout: 0.15, open_timeout: 0.15)
    }.to raise_error(Net::OpenTimeout)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(elapsed).to be < 1.0
  ensure
    transport&.close
    server&.close
    acceptor&.join(1)
    accepted&.each { |sock| sock.close unless sock.closed? }
  end

  it "enforces WebSocketConnection timeouts against silent loopback TLS and upgrade servers" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    accepted = []
    acceptor = Thread.new do
      loop do
        accepted << server.accept
      end
    rescue IOError, Errno::EBADF
      nil
    end
    acceptor.report_on_exception = false

    wss_conn = Sprites::WebSocketConnection.new("wss://127.0.0.1:#{port}/v1/sprites/demo/exec", timeout: 0.15)
    wss_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { wss_conn.connect! }.to raise_error(Net::OpenTimeout)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - wss_started).to be < 1.0

    ws_conn = Sprites::WebSocketConnection.new("ws://127.0.0.1:#{port}/v1/sprites/demo/exec", timeout: 0.15)
    ws_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { ws_conn.connect! }.to raise_error(Net::ReadTimeout)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - ws_started).to be < 1.0
  ensure
    wss_conn&.close
    ws_conn&.close
    server&.close
    acceptor&.join(1)
    accepted&.each { |sock| sock.close unless sock.closed? }
  end

  it "evicts idle keep-alive sockets after peer TCP RST or FIN before sending the next request" do
    %i[rst fin].each do |mode|
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.ip_port
      handled = 0
      acceptor = Thread.new do
        2.times do |idx|
          sock = server.accept
          handled += 1
          while (line = sock.gets) && line != "\r\n"; end
          sock.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok")
          sock.flush
          if idx == 0
            sleep 0.03
            sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii")) if mode == :rst
          end
          sock.close
        end
      rescue IOError, SystemCallError
        nil
      end
      acceptor.report_on_exception = false

      base_url = "http://127.0.0.1:#{port}"
      transport = Sprites::HTTPTransport.new(base_url:, timeout: 5)
      uri = URI("#{base_url}/v1/sprites")
      expect(transport.request(uri, Net::HTTP::Get.new(uri)).body).to eq("ok")
      sleep 0.1
      # Second request must discard the dead idle socket and dial a fresh connection (0 bytes lost).
      expect(transport.request(uri, Net::HTTP::Put.new(uri)).body).to eq("ok")
      expect(handled).to eq(2)
      acceptor.join(2)
    ensure
      transport&.close
      server&.close
      acceptor&.join(1)
    end
  end

  it "raises Sprites::ConnectionSetupError when peer resets during TLS handshake" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    acceptor = Thread.new do
      2.times do
        sock = server.accept
        sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
        sock.close
      end
    rescue IOError, SystemCallError
      nil
    end
    acceptor.report_on_exception = false

    transport = Sprites::HTTPTransport.new(base_url: "https://127.0.0.1:#{port}", timeout: 5)
    uri = URI("https://127.0.0.1:#{port}/v1/sprites")
    http_error = nil
    expect {
      transport.request(uri, Net::HTTP::Get.new(uri))
    }.to raise_error(Sprites::ConnectionSetupError) { |raised| http_error = raised }
    expect(http_error.phase).to eq(:http_connect)
    expect(http_error.cause).to be_a(Exception)

    ws_conn = Sprites::WebSocketConnection.new("wss://127.0.0.1:#{port}/v1/sprites/demo/exec", timeout: 5)
    ws_error = nil
    expect {
      ws_conn.connect!
    }.to raise_error(Sprites::ConnectionSetupError) { |raised| ws_error = raised }
    expect(ws_error.phase).to eq(:tls_handshake)
    expect(ws_error.cause).to be_a(Exception)
  ensure
    ws_conn&.close
    transport&.close
    server&.close
    acceptor&.join(1)
  end

  it "handles concurrent read, write, ping keepalive, and close on a real TLS 1.3 WebSocket SSLSocket" do
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
    cert.issuer = cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest.new("SHA256"))

    server_ctx = OpenSSL::SSL::SSLContext.new
    server_ctx.cert = cert
    server_ctx.key = key
    server_ctx.min_version = OpenSSL::SSL::TLS1_3_VERSION

    client_ctx = OpenSSL::SSL::SSLContext.new
    client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE

    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    server_errors = Queue.new
    server_thread = Thread.new do
      tcp = server.accept
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, server_ctx)
      ssl.sync_close = true
      ssl.accept

      request = +""
      request << ssl.readpartial(1024) until request.include?("\r\n\r\n")
      ws_key = request[/^Sec-WebSocket-Key:\s*(.+)\r$/i, 1]
      accept = Base64.strict_encode64(Digest::SHA1.digest("#{ws_key}#{Sprites::WebSocketConnection::WEBSOCKET_GUID}"))
      ssl.write(
        "HTTP/1.1 101 Switching Protocols\r\n" \
        "Upgrade: websocket\r\nConnection: Upgrade\r\n" \
        "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
      )

      writer = Thread.new do
        200.times do |idx|
          payload = "S#{idx}".b
          ssl.write([0x82, payload.bytesize].pack("CC") + payload)
        end
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil
      end

      received_binaries = 0
      loop do
        header = ssl.read(2)
        break unless header&.bytesize == 2

        first, second = header.unpack("CC")
        opcode = first & 0x0F
        len = second & 0x7F
        len = ssl.read(2).unpack1("n") if len == 126
        len = ssl.read(8).unpack1("Q>") if len == 127
        mask = ssl.read(4)
        payload = len.zero? ? +"".b : ssl.read(len)
        decoded = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i & 3) }.pack("C*")
        case opcode
        when 0x02
          received_binaries += 1
        when 0x09
          ssl.write([0x8A, decoded.bytesize].pack("CC") + decoded)
        when 0x08
          break
        end
      end
      writer.join(2)
      received_binaries
    rescue StandardError => e
      server_errors << e
      0
    ensure
      ssl&.close unless ssl&.closed?
      tcp&.close unless tcp&.closed?
    end
    server_thread.report_on_exception = false

    c_tcp = TCPSocket.new("127.0.0.1", port)
    c_ssl = OpenSSL::SSL::SSLSocket.new(c_tcp, client_ctx)
    c_ssl.sync_close = true
    c_ssl.connect

    ws_conn = Sprites::WebSocketConnection.new(
      "wss://127.0.0.1:#{port}/v1/sprites/demo/exec",
      timeout: 5,
      ping_interval: 0.01,
      pong_wait: 1.0
    )
    allow(ws_conn).to receive(:create_socket).and_return(c_ssl)
    ws_conn.connect!

    received_from_server = 0
    reader = Thread.new do
      while received_from_server < 200
        msg = ws_conn.read_message
        break unless msg

        received_from_server += 1 if msg.first == :binary
      end
    end
    writer = Thread.new do
      200.times { |idx| ws_conn.write_binary("C#{idx}".b) }
    end

    expect(writer.join(5)).to eq(writer)
    expect(reader.join(5)).to eq(reader)
    expect(received_from_server).to eq(200)
    expect(ws_conn.last_error).to be_nil

    ws_conn.close
    expect(ws_conn).to be_closed
    expect(server_thread.join(5)).to eq(server_thread)
    expect(server_errors).to be_empty
    expect(server_thread.value).to eq(200)
  ensure
    ws_conn&.close
    server&.close
    server_thread&.join(1)
  end
end
