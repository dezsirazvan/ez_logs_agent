# frozen_string_literal: true

module EzLogsAgent
  # Minimal, defensive logging utility for the gem.
  # Delegates to Rails.logger when available, falls back to STDERR.
  # Never raises exceptions, never crashes the host application.
  module Logger
    LOG_LEVELS = {
      debug: 0,
      info: 1,
      warn: 2,
      error: 3
    }.freeze

    # Module-level state (not inside `class << self`, where it would belong to the singleton class).
    @throttle = {}
    @throttle_lock = Mutex.new

    class << self
      def debug(message)
        log(:debug, message)
      end

      def info(message)
        log(:info, message)
      end

      def warn(message)
        throttled(:warn, message)
      end

      def error(message)
        throttled(:error, message)
      end

      # Test-only.
      def reset_throttle!
        @throttle_lock.synchronize { @throttle.clear }
      end

      # Logs at :info regardless of the configured log_level. Reserved for
      # the one startup line that tells users whether capture is on.
      def notice(message)
        log(:info, message, force: true)
      end

      private

      # A warning or an error repeated (EZLogs unreachable, a revoked key, one bad row in a loop of a
      # million) is written once a minute with how many like it were left out, never once each: the
      # app's logs must never fill with ours. Messages alike once their numbers are ignored.
      THROTTLE_SECONDS = 60
      THROTTLE_KEYS = 200

      def throttled(level, message)
        text = message.to_s
        key = "#{level}:#{text.gsub(/\d+/, '#')[0, 160]}"
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        suppressed = @throttle_lock.synchronize do
          entry = @throttle[key]
          if entry && now - entry[0] < THROTTLE_SECONDS
            entry[1] += 1
            next nil
          end
          @throttle.clear if @throttle.size >= THROTTLE_KEYS
          @throttle[key] = [now, 0]
          entry ? entry[1] : 0
        end
        return if suppressed.nil?

        log(level, suppressed.positive? ? "#{text} (and #{suppressed} more like this in the last minute)" : text)
      rescue StandardError
        nil
      end

      def log(level, message, force: false)
        # Early return if this log level should not be logged
        return unless force || should_log?(level)

        prefixed_message = "[EzLogsAgent] #{message}"

        if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
          Rails.logger.public_send(level, prefixed_message)
        else
          # Fallback to stderr when Rails.logger is not available
          # Note: should_log? already checked above, so this respects log_level
          $stderr.puts("[#{level.upcase}] #{prefixed_message}")
        end
      rescue => e
        # Defensive: logging must never crash the host application.
        # Silently swallow any logging errors.
        nil
      end

      def should_log?(level)
        configured_level = EzLogsAgent.configuration.log_level
        LOG_LEVELS[level] >= LOG_LEVELS[configured_level]
      rescue => e
        # If we can't determine log level, allow logging (fail open).
        true
      end
    end
  end
end
