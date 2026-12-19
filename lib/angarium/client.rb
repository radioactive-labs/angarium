require "httpx"
require "angarium/capped_response_body"

module Angarium
  # Thin wrapper over HTTPX. Returns a plain result struct so callers/tests
  # never touch HTTPX response objects directly. Note: HTTPX does NOT follow
  # redirects unless the :follow_redirects plugin is enabled, so we intentionally
  # leave it disabled so a 3xx to an internal URL can't bypass SSRF checks.
  class Client
    Result = Struct.new(:success, :code, :body, :error, :duration, :headers) do
      def success? = success
    end

    def post(url, body:, headers:, addresses: nil)
      conn = self.class.connection
      conn = conn.with(addresses: addresses) if addresses && !addresses.empty?

      started = monotonic
      response = conn.post(url, body: body, headers: headers)
      duration = monotonic - started

      if response.is_a?(HTTPX::ErrorResponse)
        return Result.new(success: false,
          error: "#{response.error.class}: #{response.error.message}",
          duration: duration,
          headers: {})
      end

      # The body was already capped while streaming (see CappedResponseBody).
      # It is receiver-controlled and may not be persistable text (non-UTF-8
      # bytes, a NUL, or a multibyte char the byte cap splits);
      # DeliveryAttempt#normalizes sanitizes it at persistence time, so this
      # stays a pure transport concern.
      body = response.body.to_s

      Result.new(
        success: (200..299).cover?(response.status),
        code: response.status,
        body: body,
        duration: duration,
        headers: response.headers.to_h.transform_keys(&:downcase)
      )
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def self.connection
      config = Angarium.config
      HTTPX.plugin(CappedResponseBody).with(
        headers: {
          "user-agent" => config.user_agent,
          "content-type" => "application/json",
          # Ask for an uncompressed body and never inflate one: the cap counts
          # raw bytes, and a small gzip "bomb" could otherwise expand without bound.
          "accept-encoding" => "identity"
        },
        decompress_response_body: false,
        response_body_cap: config.max_response_body_bytes,
        max_response_headers: 100,
        max_response_header_value_size: 16_384,
        timeout: {
          connect_timeout: config.open_timeout,
          read_timeout: config.http_timeout
        }
      )
    end
  end
end
