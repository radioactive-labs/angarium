# frozen_string_literal: true

module Angarium
  # HTTPX plugin that bounds how much of a receiver's response body is held.
  #
  # HTTPX normally buffers the whole body (in memory, spilling to a Tempfile past
  # 112KB) before we ever see it, so truncating afterwards still lets a hostile
  # receiver make a worker download and materialize gigabytes. This plugin keeps
  # only the first `response_body_cap` bytes as they arrive and discards the
  # rest, so memory stays bounded no matter what the receiver sends.
  #
  # Unlike HTTPX's own :max_response_body_size (which raises), discarding keeps
  # the response's status code: a receiver that answers 200 with a huge body
  # still counts as delivered, so we don't retry (and duplicate) a webhook the
  # receiver already processed.
  #
  # The cap counts raw bytes, so the client also disables response
  # decompression; otherwise one small gzip chunk could inflate past any cap.
  module CappedResponseBody
    def self.extra_options(options)
      options.merge(response_body_cap: nil)
    end

    module OptionsMethods
      private

      def option_response_body_cap(value)
        return nil if value.nil?

        bytes = Integer(value)
        raise TypeError, ":response_body_cap must be >= 0" if bytes.negative?

        bytes
      end
    end

    module ResponseBodyMethods
      def write(chunk)
        cap = @options.response_body_cap
        return super if cap.nil?

        room = cap - @length
        # Already full: drop the bytes on the floor (the socket is still drained,
        # so the connection stays usable).
        return chunk.bytesize if room <= 0

        super((chunk.bytesize > room) ? chunk.byteslice(0, room) : chunk)
        chunk.bytesize
      end
    end
  end
end
