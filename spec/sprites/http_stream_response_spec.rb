# frozen_string_literal: true

require "spec_helper"

RSpec.describe Sprites::HTTPStreamResponse do
  class FakeStreamingHTTP
    attr_reader :finish_count

    def initialize(response, on_finish: nil)
      @response = response
      @on_finish = on_finish
      @started = true
      @finish_count = 0
    end

    def request(_request)
      yield @response
    end

    def started? = @started

    def finish
      @finish_count += 1
      @started = false
      @on_finish&.call
    end
  end

  class FakeStreamingResponse
    attr_reader :code

    def initialize(code: "200", headers: {}, &reader)
      @code = code
      @headers = headers
      @reader = reader
    end

    def each_header(&block) = @headers.each(&block)
    def read_body(&block) = @reader.call(&block)
  end

  let(:uri) { URI("https://api.example.test/v1/sprites/demo/checkpoint") }
  let(:request) { Net::HTTP::Post.new(uri) }

  it "returns after response headers and exposes body chunks incrementally" do
    release = Queue.new
    response = FakeStreamingResponse.new(headers: { "content-type" => "application/x-ndjson" }) do |&emit|
      emit.call("{\"type\":\"info\"}\n")
      release.pop
      emit.call("{\"type\":\"complete\"}\n")
    end
    http = FakeStreamingHTTP.new(response)
    stream = described_class.new(
      uri:,
      request:,
      timeout: 30,
      connection_factory: ->(*) { http }
    ).start

    expect(stream.code).to eq("200")
    expect(stream.connection_open?).to be true
    expect(stream.body.gets).to eq("{\"type\":\"info\"}\n")
    release << true
    expect(stream.body.gets).to eq("{\"type\":\"complete\"}\n")
    expect(stream.body.gets).to be_nil
  ensure
    stream&.close
  end

  it "closes an in-flight producer and invokes release exactly once" do
    waiting = Queue.new
    released = Queue.new
    callbacks = 0
    response = FakeStreamingResponse.new do |_emit|
      waiting << true
      released.pop
    end
    http = FakeStreamingHTTP.new(response, on_finish: -> { released << true })
    stream = described_class.new(
      uri:,
      request:,
      timeout: 30,
      on_release: -> { callbacks += 1 },
      connection_factory: ->(*) { http }
    ).start
    waiting.pop

    stream.close

    expect(stream).to be_closed
    expect(stream.connection_open?).to be false
    expect(callbacks).to eq(1)
    expect(http.finish_count).to be >= 1
  end

  it "raises connection failures before publishing a response" do
    stream = described_class.new(
      uri:,
      request:,
      timeout: 30,
      connection_factory: ->(*) { raise SocketError, "offline" }
    )

    expect { stream.start }.to raise_error(SocketError, "offline")
    expect(stream).to be_closed
  end

  it "applies independent open_timeout and write_timeout on Net::HTTP" do
    fake_http = instance_double(
      Net::HTTP,
      "use_ssl=": nil,
      "open_timeout=": nil,
      "read_timeout=": nil,
      "write_timeout=": nil,
      "max_retries=": nil,
      start: nil,
      started?: false
    )
    allow(Net::HTTP).to receive(:new).and_return(fake_http)

    stream = described_class.new(
      uri:,
      request:,
      timeout: 300,
      open_timeout: 12,
      write_timeout: 18
    )
    built = stream.send(:build_connection, uri)

    expect(built).to equal(fake_http)
    expect(fake_http).to have_received(:open_timeout=).with(12.0)
    expect(fake_http).to have_received(:read_timeout=).with(300.0)
    expect(fake_http).to have_received(:write_timeout=).with(18.0)
    expect(fake_http).to have_received(:max_retries=).with(0)
  ensure
    stream&.close
  end

  it "passes client.timeout as open_timeout and write_timeout from Client#stream_request" do
    captured = nil
    fake_stream = instance_double(described_class, start: nil, close: nil)
    allow(fake_stream).to receive(:start).and_return(fake_stream)
    allow(described_class).to receive(:new) do |**kwargs|
      captured = kwargs
      fake_stream
    end

    client = Sprites::Client.new("token", base_url: "https://api.example.test", timeout: 9)
    client.send(:http_get_stream, "/v1/sprites")

    expect(captured[:timeout]).to eq(300)
    expect(captured[:open_timeout]).to eq(9.0)
    expect(captured[:write_timeout]).to eq(9.0)
  ensure
    client&.close
  end
end
