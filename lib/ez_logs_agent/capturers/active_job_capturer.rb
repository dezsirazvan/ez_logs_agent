# frozen_string_literal: true

module EzLogsAgent
  module Capturers
    # ActiveJob hooks for correlation propagation and job execution capture.
    #
    # This capturer provides first-class ActiveJob support with two responsibilities:
    #
    # 1. **Enqueue-Time (Correlation Propagation)**:
    #    - Uses `before_enqueue` callback to inject correlation_id into job
    #    - Preserves causal chain: HTTP → Job → Job
    #
    # 2. **Execution-Time (Job Capture)**:
    #    - Uses `around_perform` callback to capture job execution as background_job events
    #    - Restores correlation_id from job
    #    - Measures duration and captures success/failure outcome
    #
    # == Serialization Support
    #
    # ActiveJob's metadata hash is NOT automatically serialized. This capturer
    # overrides `serialize` and `deserialize` to persist the correlation_id
    # across job serialization (required for Async adapter and other adapters
    # that serialize jobs).
    #
    # == Sidekiq Adapter Detection
    #
    # If the job's queue adapter is Sidekiq, this capturer:
    # - STILL propagates correlation at enqueue-time
    # - SKIPS execution capture (defers to Sidekiq server middleware)
    #
    # This prevents double events when Sidekiq is the adapter.
    #
    # == Installation
    #
    # This capturer is automatically installed by Railtie when ActiveJob
    # is detected and `capture_jobs = true`.
    #
    # For manual installation (if not using Rails):
    #
    #   EzLogsAgent::Capturers::ActiveJobCapturer.install
    #
    class ActiveJobCapturer
      @serialization_installed = false

      class << self
        # Installs ActiveJob hooks for correlation propagation and job capture.
        #
        # This method is idempotent and can be called multiple times safely.
        #
        # @return [void]
        def install
          return unless defined?(ActiveJob)

          # Memoize config values that the per-job hot path reads on
          # every execute. Without this, capture_execution dispatches
          # into EzLogsAgent.configuration twice per job (once for
          # capture_jobs, once for all_excluded_job_classes). On
          # job-heavy apps that's measurable. Runtime mutations need
          # uninstall! + install.
          @capture_enabled =
            begin
              EzLogsAgent.configuration.capture_jobs
            rescue StandardError
              false
            end
          @excluded_job_classes =
            begin
              EzLogsAgent.configuration.all_excluded_job_classes.dup.freeze
            rescue StandardError
              [].freeze
            end

          install_serialization_hooks unless @serialization_installed

          ActiveJob::Base.before_enqueue do |job|
            ActiveJobCapturer.propagate_correlation(job)
          end

          ActiveJob::Base.around_perform do |job, block|
            ActiveJobCapturer.capture_execution(job, block)
          end

          EzLogsAgent::Logger.debug("[ActiveJobCapturer] Hooks installed")
        rescue StandardError => e
          EzLogsAgent::Logger.error("[ActiveJobCapturer] Installation failed: #{e.class}")
        end

        # Propagates correlation_id from current context into job.
        #
        # Runs at enqueue-time (when job is scheduled).
        # Stores correlation in `ezlogs_correlation_id` attribute which
        # survives serialization/deserialization.
        #
        # @param job [ActiveJob::Base] The job being enqueued
        # @return [void]
        def propagate_correlation(job)
          # The current action's id, the same one its database writes carry: a request's, a job's,
          # or a console line's / task's / runner script's (Command.correlation).
          correlation_id = EzLogsAgent::Command.correlation(job: true)
          return unless correlation_id && !correlation_id.empty?

          job.ezlogs_correlation_id = correlation_id
        rescue StandardError => e
          EzLogsAgent::Logger.error("[ActiveJobCapturer] Correlation propagation failed: #{e.class}")
        end

        # Captures job execution as a background_job event.
        #
        # Runs at execution-time (when job executes).
        # Skips capture if job uses Sidekiq adapter (prevents double events).
        #
        # IMPORTANT: When jobs run inline (Async adapter, perform_now, test adapter),
        # they execute in the same thread as the caller (HTTP request or parent job).
        # We must save and restore the previous correlation to avoid clearing the
        # outer context's correlation. This applies to:
        # - Development with Async adapter
        # - Production with perform_now calls
        # - Test environments
        # - Any synchronous job execution
        #
        # @param job [ActiveJob::Base] The job being executed
        # @param block [Proc] The job execution block
        # @return [Object] The result of the job execution
        def capture_execution(job, block)
          # Save the previous correlation (from HTTP middleware or parent job) first, so the ensure
          # puts it back on every path, early returns included
          previous_correlation = begin
            EzLogsAgent::Correlation.current
          rescue StandardError
            nil # never stop the job over this
          end
          previous_run = begin
            EzLogsAgent::Correlation.job_run
          rescue StandardError
            nil # never stop the job over this
          end

          # Memoized at install time for hot-path perf. If we haven't
          # installed yet (specs that test capture_execution directly),
          # fall back to a live config read so the behavior matches.
          enabled = defined?(@capture_enabled) ? @capture_enabled : EzLogsAgent.configuration.capture_jobs
          return block.call unless enabled
          # Run by an excluded job (`perform_now`, or the inline adapter): housekeeping with it, or it
          # would start an action of its own.
          return block.call if EzLogsAgent::Correlation.in_excluded_job?

          if sidekiq_adapter?(job)
            EzLogsAgent::Logger.debug("[ActiveJobCapturer] Skipping capture (Sidekiq adapter)")
            return block.call
          end

          if excluded_job_class?(job)
            EzLogsAgent::Logger.debug("[ActiveJobCapturer] Skipping capture (excluded job class: #{job.class.name})")
            # Nothing it writes is sent either (as an excluded path): never shown, it would only be stored.
            return EzLogsAgent::Correlation.excluding(job: true) { block.call }
          end


          # Use job's propagated correlation, fall back to current context, or generate new. A job run
          # inside a console line / rake task / runner (EzLogsAgent::Command) never inherits it: a
          # worker loop run as a task would otherwise fold unrelated jobs into the task's action.
          inherited = previous_correlation unless EzLogsAgent::Command.actor
          enqueued_by = extract_correlation(job)
          # A job run more than an hour after its action started is its own action.
          enqueued_by = nil if enqueued_by && !EzLogsAgent::Correlation.recent_for_job?(enqueued_by)
          correlation_id = enqueued_by || inherited || EzLogsAgent::Correlation.generate
          EzLogsAgent::Correlation.current = correlation_id
          EzLogsAgent::Correlation.job_run = SecureRandom.hex(8) # this run's own, its calls carry it

          start_time = Time.now
          result = EzLogsAgent::Command.in_job { block.call }
          duration_ms = ((Time.now - start_time) * 1000).to_i

          capture_success(job, correlation_id, duration_ms, start_time)
          result
        rescue StandardError => error
          # Only a job this capturer started timing (not one skipped above: capture off, excluded)
          capture_failure(job, correlation_id, error, start_time) if start_time
          raise
        ensure
          # A Resque child ends with exit! right after its job: send the job's events now.
          EzLogsAgent::FlushScheduler.flush_now_bounded if previous_correlation.nil? && EzLogsAgent::FlushScheduler.resque_child?
          # Restore previous correlation instead of unconditionally clearing.
          # This is critical for inline jobs that run in the same thread as the caller.
          begin
            EzLogsAgent::Correlation.job_run = previous_run
            if previous_correlation
              EzLogsAgent::Correlation.current = previous_correlation
            else
              EzLogsAgent::Correlation.clear
            end
          rescue StandardError
            nil # never let the cleanup replace the job's own result or error
          end
        end

        private

        # Installs serialization hooks on ActiveJob::Base to persist correlation_id
        # across job serialization/deserialization.
        #
        # This is required because ActiveJob's metadata hash is NOT automatically
        # serialized. We override `serialize` and `deserialize` to include our
        # correlation_id in the job data.
        #
        # @return [void]
        def install_serialization_hooks
          return if @serialization_installed

          ActiveJob::Base.class_eval do
            attr_accessor :ezlogs_correlation_id
          end

          ActiveJob::Base.prepend(Module.new do
            def serialize
              super.merge("ezlogs_correlation_id" => @ezlogs_correlation_id)
            end

            def deserialize(job_data)
              super
              @ezlogs_correlation_id = job_data["ezlogs_correlation_id"]
            end
          end)

          @serialization_installed = true
          EzLogsAgent::Logger.debug("[ActiveJobCapturer] Serialization hooks installed")
        rescue StandardError => e
          EzLogsAgent::Logger.error("[ActiveJobCapturer] Failed to install serialization hooks: #{e.class}")
        end

        # Checks if job uses Sidekiq adapter.
        #
        # Compares by class name string rather than `is_a?` against the
        # SidekiqAdapter constant. Rails registers `ActiveJob::QueueAdapters::SidekiqAdapter`
        # for lazy autoload even when sidekiq isn't in the bundle; touching
        # the constant triggers Zeitwerk to load the adapter file, which
        # `require`s sidekiq and raises Gem::LoadError on hosts running a
        # different adapter (e.g. SolidQueue).
        #
        # @param job [ActiveJob::Base] The job instance
        # @return [Boolean] true if Sidekiq adapter, false otherwise
        def sidekiq_adapter?(job)
          job.class.queue_adapter.class.name == "ActiveJob::QueueAdapters::SidekiqAdapter"
        rescue StandardError
          false
        end

        # Checks if job class is in the excluded list.
        #
        # @param job [ActiveJob::Base] The job instance
        # @return [Boolean] true if excluded, false otherwise
        def excluded_job_class?(job)
          # Memoized at install time for perf. Fall back to a live read
          # for specs that don't call install (see capture_execution).
          excluded = defined?(@excluded_job_classes) ? @excluded_job_classes : EzLogsAgent.configuration.all_excluded_job_classes
          excluded.include?(job.class.name)
        rescue StandardError
          false
        end

        # Extracts correlation_id from job.
        #
        # @param job [ActiveJob::Base] The job instance
        # @return [String, nil] The correlation_id if present
        def extract_correlation(job)
          return nil unless job.respond_to?(:ezlogs_correlation_id)

          correlation = job.ezlogs_correlation_id
          correlation if correlation && !correlation.empty?
        rescue StandardError
          nil
        end

        # Captures successful job execution.
        #
        # @param job [ActiveJob::Base] The job instance
        # @param correlation_id [String] The correlation ID
        # @param duration_ms [Integer] Job execution duration in milliseconds
        # @param start_time [Time] Job start time
        # @return [void]
        def capture_success(job, correlation_id, duration_ms, start_time)
          event = EzLogsAgent::EventBuilder.build(
            source_type: :background_job,
            source_data: extract_job_data(job),
            outcome: :success,
            correlation_id: correlation_id,
            duration_ms: duration_ms,
            timestamp: start_time
          )

          EzLogsAgent::Buffer.push(event)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[ActiveJobCapturer] Failed to capture success event: #{e.class}")
        end

        # Captures failed job execution.
        #
        # @param job [ActiveJob::Base] The job instance
        # @param correlation_id [String] The correlation ID
        # @param error [StandardError] The error that caused the failure
        # @param start_time [Time] Job start time
        # @return [void]
        def capture_failure(job, correlation_id, error, start_time)
          event = EzLogsAgent::EventBuilder.build(
            source_type: :background_job,
            source_data: extract_job_data(job),
            outcome: :failure,
            correlation_id: correlation_id,
            error_message: "#{error.class}: #{error.message}",
            timestamp: start_time
          )

          EzLogsAgent::Buffer.push(event)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[ActiveJobCapturer] Failed to capture failure event: #{e.class}")
        end

        # Extracts relevant job data for event source_data.
        #
        # @param job [ActiveJob::Base] The job instance
        # @return [Hash] Job metadata for source_data
        def extract_job_data(job)
          {
            job_class: job.class.name,
            run_id: EzLogsAgent::Correlation.job_run,
            queue: job.queue_name,
            arguments: extract_arguments(job),
            # Which run of which job: two jobs of one class in an action stay two (a failure is never
            # hidden by another job's success); a retry keeps its job's id. Retry number as Sidekiq's
            # capture sends it: none on the first run, 1 on the first retry.
            job_id: (job.job_id if job.respond_to?(:job_id)),
            retry_count: (job.executions.to_i - 1 if job.respond_to?(:executions) && job.executions.to_i > 1)
          }.compact
        end

        # Pull sanitized arguments off the job. We prefer
        # `job.serialize["arguments"]` (the JSON-safe form that survives
        # Redis/Sidekiq) over `job.arguments` (live Ruby objects, can
        # include AR records). Sanitizer collapses non-primitive top-
        # level values to "[Object]" so giant graphs never ship.
        #
        # Returns nil when no arguments are present so `.compact` drops
        # the field entirely — keeps the source_data clean for jobs
        # like health-checks that take no args.
        def extract_arguments(job)
          serialized = serialize_safely(job)
          raw = serialized && serialized["arguments"]
          raw = job.arguments if raw.nil? && job.respond_to?(:arguments)
          return nil if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)

          EzLogsAgent::Sanitizer.sanitize_args(raw)
        rescue StandardError => e
          EzLogsAgent::Logger.debug("[ActiveJobCapturer] argument extraction failed: #{e.class}")
          nil
        end

        def serialize_safely(job)
          return nil unless job.respond_to?(:serialize)

          job.serialize
        rescue StandardError
          nil
        end
      end
    end
  end
end
