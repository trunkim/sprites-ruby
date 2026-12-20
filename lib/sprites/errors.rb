# frozen_string_literal: true

module Sprites
  # SDK 基础异常类
  class Error < StandardError; end

  # Provider 返回成功 HTTP status，但响应体不符合 SDK 声明的 JSON contract。
  #
  # 不保留原始 body，避免把凭证、用户数据或二进制污染带入日志；调用方仍可用
  # 结构化元数据判断这是可观测性失败，而不是业务拒绝。
  class ProtocolError < Error
    attr_reader :status_code, :content_type, :body_bytes

    def initialize(status_code:, content_type:, body_bytes:)
      @status_code = Integer(status_code)
      @content_type = content_type.to_s
      @body_bytes = Integer(body_bytes)
      rendered_content_type = @content_type.empty? ? "unknown" : @content_type
      super(
        "invalid JSON response " \
          "(status #{@status_code}, content-type #{rendered_content_type}, bytes #{@body_bytes})"
      )
    end
  end

  # WebSocket HTTP Upgrade 握手被服务端以非 101 状态拒绝。
  class WebSocketHandshakeError < Error
    attr_reader :status_code

    def initialize(status_code:, message: nil)
      @status_code = status_code.nil? ? nil : Integer(status_code)
      super(message || "WebSocket handshake failed (HTTP #{@status_code || 'unknown'})")
    end
  end

  # DNS/TCP/TLS 建连阶段失败：尚未发出任何 HTTP 请求或 WebSocket Upgrade 字节，
  # 调用方可据此确信远端未受理本次操作，并保留原始底层异常作为 cause。
  class ConnectionSetupError < Error
    attr_reader :phase

    def initialize(message = nil, phase: nil)
      @phase = phase&.to_sym
      super(message || "connection setup failed")
    end
  end

  # WebSocket 连接在收到远端进程退出终态前关闭。
  # 保留 RFC 6455 close code/reason、是否由本地主动关闭，以及底层 socket/TLS/keepalive cause。
  class ConnectionClosedError < Error
    attr_reader :close_code, :close_reason, :closed_locally

    def initialize(message = nil, close_code: nil, close_reason: nil, closed_locally: false)
      @close_code = close_code.nil? ? nil : Integer(close_code)
      @close_reason = close_reason.nil? ? nil : close_reason.to_s
      @closed_locally = closed_locally == true
      super(message || default_message)
    end

    def closed_locally? = @closed_locally

    private

    def default_message
      has_reason = !@close_reason.nil? && !@close_reason.empty?
      if @close_code && has_reason
        "connection closed (code #{@close_code}: #{@close_reason})"
      elsif @close_code
        "connection closed (code #{@close_code})"
      elsif has_reason
        "connection closed (#{@close_reason})"
      else
        "connection closed"
      end
    end
  end

  # 命令以非零退出码结束时抛出
  #
  # @example
  #   begin
  #     sprite.command("false").run
  #   rescue Sprites::ExitError => e
  #     puts e.exit_code #=> 1
  #   end
  class ExitError < Error
    # @return [Integer] 进程退出码
    attr_reader :exit_code

    # @param code [Integer] 进程退出码
    def initialize(code)
      @exit_code = code
      super("exit status #{code}")
    end
  end

  # 收集式 exec 的非零退出错误；保留 stdout/stderr，便于调用方诊断。
  class ExecError < ExitError
    attr_reader :result

    def initialize(result)
      @result = result
      super(result.exit_code)
    end

    def stdout = result.stdout
    def stderr = result.stderr
  end

  # 在 Wait 之前未调用 Start 时抛出
  class NotStartedError < Error
    def initialize
      super("sprite: command not started")
    end
  end

  # 重复调用 Start 时抛出
  class AlreadyStartedError < Error
    def initialize
      super("sprite: already started")
    end
  end

  # API 返回的结构化错误（HTTP 4xx/5xx）
  #
  # 包含错误码、限流信息、重试时间等详细字段。
  # 通过 APIError.parse(response, body) 从 HTTP 响应中解析。
  #
  # @example 判断限流错误
  #   rescue Sprites::APIError => e
  #     if e.rate_limit_error?
  #       sleep e.get_retry_after_seconds
  #       retry
  #     end
  class APIError < Error
    # @return [String] 机器可读的错误码（如 "sprite_creation_rate_limited"）
    attr_accessor :error_code
    # @return [String] 人类可读的错误描述
    attr_accessor :message
    # @return [Integer] 限流阈值
    attr_accessor :limit
    # @return [Integer] 限流窗口（秒）
    attr_accessor :window_seconds
    # @return [Integer] 建议的重试等待秒数（来自 JSON body）
    attr_accessor :retry_after_seconds
    # @return [Integer] 当前并发数（用于并发限制错误）
    attr_accessor :current_count
    # @return [Boolean] 是否有可用的升级方案
    attr_accessor :upgrade_available
    # @return [String] 升级链接
    attr_accessor :upgrade_url
    # @return [Integer] HTTP 状态码
    attr_accessor :status_code
    # @return [Integer] Retry-After 响应头的值（秒）
    attr_accessor :retry_after_header
    # @return [Integer] X-RateLimit-Limit 响应头
    attr_accessor :rate_limit_limit
    # @return [Integer] X-RateLimit-Remaining 响应头
    attr_accessor :rate_limit_remaining
    # @return [Integer] X-RateLimit-Reset 响应头（Unix 时间戳）
    attr_accessor :rate_limit_reset

    # 创建速率限制错误码
    ERR_CODE_CREATION_RATE_LIMITED = "sprite_creation_rate_limited"
    # 并发数量限制错误码
    ERR_CODE_CONCURRENT_LIMIT_EXCEEDED = "concurrent_sprite_limit_exceeded"

    # @param attrs [Hash] 属性键值对
    def initialize(attrs = {})
      attrs.each { |k, v| public_send(:"#{k}=", v) if respond_to?(:"#{k}=") }
      super(to_s)
    end

    def to_s
      return @message if @message && !@message.empty?
      return @error_code if @error_code && !@error_code.empty?

      "API error (status #{@status_code})"
    end

    # @return [Boolean] 是否为 429 限流错误
    def rate_limit_error?
      @status_code == 429
    end

    # @return [Boolean] 是否为创建速率限制
    def creation_rate_limited?
      @error_code == ERR_CODE_CREATION_RATE_LIMITED
    end

    # @return [Boolean] 是否为并发数量超限
    def concurrent_limit_exceeded?
      @error_code == ERR_CODE_CONCURRENT_LIMIT_EXCEEDED
    end

    # 获取建议的重试等待秒数，优先使用 JSON body 中的值，回退到 Retry-After 头
    # @return [Integer]
    def get_retry_after_seconds
      return @retry_after_seconds if @retry_after_seconds && @retry_after_seconds > 0

      @retry_after_header || 0
    end

    # 从 HTTP 响应中解析 API 错误
    # @param response [Net::HTTPResponse] HTTP 响应对象
    # @param body [String] 响应体
    # @return [APIError, nil] 解析出的错误，或 nil（状态码 < 400 时）
    def self.parse(response, body)
      return nil if response.code.to_i < 400

      api_err = new(status_code: response.code.to_i)

      # 解析限流相关的响应头
      if (ra = response["Retry-After"])
        api_err.retry_after_header = ra.to_i
      end
      if (rl = response["X-RateLimit-Limit"])
        api_err.rate_limit_limit = rl.to_i
      end
      if (rr = response["X-RateLimit-Remaining"])
        api_err.rate_limit_remaining = rr.to_i
      end
      if (rs = response["X-RateLimit-Reset"])
        api_err.rate_limit_reset = rs.to_i
      end

      # 尝试解析 JSON body
      if body && !body.empty?
        begin
          data = JSON.parse(body)
          api_err.error_code = data["error"]
          api_err.message = data["message"]
          api_err.limit = data["limit"]
          api_err.window_seconds = data["window_seconds"]
          api_err.retry_after_seconds = data["retry_after_seconds"]
          api_err.current_count = data["current_count"]
          api_err.upgrade_available = data["upgrade_available"]
          api_err.upgrade_url = data["upgrade_url"]
        rescue JSON::ParserError
          api_err.message = body
        end
      end

      if (api_err.message.nil? || api_err.message.empty?) &&
         (api_err.error_code.nil? || api_err.error_code.empty?)
        api_err.message = "API error (status #{api_err.status_code})"
      end

      api_err
    end
  end

  # 判断一个异常是否为 APIError，是则返回该错误，否则返回 nil
  # @param err [Exception]
  # @return [APIError, nil]
  def self.api_error?(err)
    err.is_a?(APIError) ? err : nil
  end

  # 判断一个异常是否为限流错误（HTTP 429），是则返回该错误
  # @param err [Exception]
  # @return [APIError, nil]
  def self.rate_limit_error?(err)
    api_err = api_error?(err)
    api_err&.rate_limit_error? ? api_err : nil
  end
end
