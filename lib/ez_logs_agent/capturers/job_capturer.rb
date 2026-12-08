# frozen_string_literal: true

module EzLogsAgent
  module Capturers
    class JobCapturer
      # Sidekiq client middleware that propagates correlation_id
      # from the current request context into enqueued job payloads.
      #
      # This middleware runs at enqueue-time (when a job is scheduled),
      # NOT at execution-time.
      #
      # == Behavior
      #
      # - Reads EzLogsAgent::Correlation.current
      # - If present, injects it into job["correlation_id"]
      # - Never overwrites existing job["correlation_id"]
      # - Never raises exceptions
      # - Always yields to next middleware
      #
      # == Registration
      #
      # Note: This middleware is automatically registered by Railtie.
      # Users do NOT need to manually configure it.
      #
      # For manual setup (if not using Rails), add to your Sidekiq initializer:
      #
      #   Sidekiq.configure_client do |config|
      #     config.client_middleware do |chain|
      #       chain.add EzLogsAgent::Capturers::JobCapturer::ClientMiddleware
      #     end
      #   end
      #
      class ClientMiddleware
        # Sidekiq client middleware hook.
        #
        # @param worker_class [Class] The worker class being enqueued
        # @param job [Hash] The Sidekiq job payload (mutable)
        # @param queue [String] The queue name
        # @param redis_pool [ConnectionPool] Sidekiq's Redis connection pool
        # @yield Passes control to the next middleware in the chain
        # @return [void]
        def call(worker_class, job, queue, redis_pool)
          # Defensive: ensure job is a Hash
          return yield unless job.is_a?(Hash)

          begin
            # The current action's id, the same one its database writes carry (Command.correlation):
            # a request's, a job's, or a console line's / task's / runner script's.
            # An ActiveJob on the Sidekiq adapter ("wrapped") was already counted by ActiveJob's enqueue.
            correlation_id = EzLogsAgent::Command.correlation(job: !job.key?("wrapped"))

            # Only inject if:
            # 1. correlation_id is present and not empty
            # 2. job doesn't already have one
            usable = correlation_id && correlation_id.respond_to?(:empty?) && !correlation_id.empty?
            unless job.key?("correlation_id")
              # Outside any action (a console, a task, a scheduler) the job gets its own id now, in its
              # payload: Sidekiq retries that same payload, so every attempt is one action.
              job["correlation_id"] = usable ? correlation_id : EzLogsAgent::Correlation.generate
            end
          rescue StandardError => e
            # Never crash the host application during correlation injection
            # Log error, then continue
            EzLogsAgent::Logger.error("[JobCapturer::ClientMiddleware] Error during correlation injection: #{e.class}")
          end

          # Always yield to next middleware
          yield
        end
      end

      # Sidekiq server middleware that captures background job execution
      # as background_job events.
      #
      # This middleware runs at execution-time (when the job runs),
      # NOT at enqueue-time.
      #
      # == Behavior
      #
      # - Restores correlation_id from job["correlation_id"] (or generates new one)
      # - Measures job execution duration
      # - Captures success or failure outcome
      # - Re-raises exceptions after capturing failure
      # - Always clears correlation_id in ensure block
      # - Respects capture_jobs configuration flag
      #
      # == Registration
      #
      # Note: This middleware is automatically registered by Railtie.
      # Users do NOT need to manually configure it.
      #
      # For manual setup (if not using Rails), add to your Sidekiq initializer:
      #
      #   Sidekiq.configure_server do |config|
      #     config.server_middleware do |chain|
      #       chain.add EzLogsAgent::Capturers::JobCapturer::ServerMiddleware
      #     end
      #   end
      #
      class ServerMiddleware
        # Sidekiq server middleware hook.
        #
        # @param worker [Object] The worker instance executing the job
        # @param job [Hash] The Sidekiq job payload
        # @param queue [String] The queue name
        # @yield Executes the job
        # @return [void]
        def call(worker, job, queue)
          # The caller's correlation, put back afterwards on every path (early returns included): a
          # job run inline (Sidekiq::Testing, a console line, a rake task) must not wipe it.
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

          # Skip capture if disabled
          return yield unless EzLogsAgent.configuration.capture_jobs
          # Run inline by an excluded job: housekeeping with it
          return yield if EzLogsAgent::Correlation.in_excluded_job?

          # Skip excluded job classes (health checks, infrastructure jobs).
          # Match against the underlying ActiveJob class too, not just the wrapper.
          if excluded_job_class?(worker, job)
            EzLogsAgent::Logger.debug("[JobCapturer::ServerMiddleware] Skipping capture (excluded job class: #{resolve_job_class(worker, job)})")
            # Nothing it writes is sent either (as an excluded path): never shown, it would only be stored.
            return EzLogsAgent::Correlation.excluding(job: true) { yield }
          end

          # Restore correlation_id from job payload (or generate new one); a job run more than an hour
          # after its action started is its own action (Correlation.recent_for_job?)
          enqueued_by = job["correlation_id"]
          correlation_id = (enqueued_by if enqueued_by && EzLogsAgent::Correlation.recent_for_job?(enqueued_by)) ||
                           (EzLogsAgent::Correlation.for_job_payload(job) unless enqueued_by) ||
                           EzLogsAgent::Correlation.generate
          EzLogsAgent::Correlation.current = correlation_id
          EzLogsAgent::Correlation.job_run = SecureRandom.hex(8) # this run's own, its calls carry it

          # Measure execution time
          start_time = Time.now
          result = EzLogsAgent::Command.in_job { yield }
          duration_ms = ((Time.now - start_time) * 1000).to_i

          # Capture success event
          capture_success(worker, job, queue, correlation_id, duration_ms, start_time)

          result
        rescue StandardError => error
          # Capture failure event (only for a job this middleware started timing), then re-raise
          capture_failure(worker, job, queue, correlation_id, error, start_time) if start_time
          raise
        ensure
          # Put the caller's correlation back (none in a worker process: cleared, as before)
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

        # Captures successful job execution.
        #
        # @param worker [Object] The worker instance
        # @param job [Hash] The Sidekiq job payload
        # @param queue [String] The queue name
        # @param correlation_id [String] The correlation ID
        # @param duration_ms [Integer] Job execution duration in milliseconds
        # @param start_time [Time] Job start time
        # @return [void]
        def capture_success(worker, job, queue, correlation_id, duration_ms, start_time)
          event = EzLogsAgent::EventBuilder.build(
            source_type: :background_job,
            source_data: extract_job_data(worker, job, queue),
            outcome: :success,
            correlation_id: correlation_id,
            duration_ms: duration_ms,
            timestamp: start_time
          )

          EzLogsAgent::Buffer.push(event)
        rescue StandardError => e
          # Defensive: never crash the host application during event capture
          EzLogsAgent::Logger.error("[JobCapturer::ServerMiddleware] Failed to capture success event: #{e.class}")
        end

        # Captures failed job execution.
        #
        # @param worker [Object] The worker instance
        # @param job [Hash] The Sidekiq job payload
        # @param queue [String] The queue name
        # @param correlation_id [String] The correlation ID
        # @param error [StandardError] The error that caused the failure
        # @param start_time [Time] Job start time
        # @return [void]
        def capture_failure(worker, job, queue, correlation_id, error, start_time)
          event = EzLogsAgent::EventBuilder.build(
            source_type: :background_job,
            source_data: extract_job_data(worker, job, queue),
            outcome: :failure,
            correlation_id: correlation_id,
            error_message: "#{error.class}: #{error.message}",
            timestamp: start_time
          )

          EzLogsAgent::Buffer.push(event)
        rescue StandardError => e
          # Defensive: never crash the host application during event capture
          EzLogsAgent::Logger.error("[JobCapturer::ServerMiddleware] Failed to capture failure event: #{e.class}")
        end

        # Extracts relevant job data for event source_data.
        #
        # When the worker is the ActiveJob+Sidekiq wrapper, we surface the
        # underlying ActiveJob class name (e.g., "ChargeCardJob") rather
        # than the wrapper class. This mirrors how Sidekiq itself resolves
        # the display class — see Sidekiq::JobLogger and Sidekiq::JobUtil:
        #
        #   job_hash["display_class"] || job_hash["wrapped"] || job_hash["class"]
        #
        # @param worker [Object] The worker instance
        # @param job [Hash] The Sidekiq job payload
        # @param queue [String] The queue name
        # @return [Hash] Job metadata for source_data
        def extract_job_data(worker, job, queue)
          {
            job_class: resolve_job_class(worker, job),
            run_id: EzLogsAgent::Correlation.job_run,
            job_id: job["jid"],
            queue: queue,
            retry_count: retry_number(job),
            arguments: extract_arguments(job)
          }.compact
        end

        # Which retry this run is. Sidekiq's failure counter "retry_count" is 0 after
        # the first failure and grows by 1 per later failure, so a run carrying it is
        # retry number retry_count + 1; a first run has none (same truthy check as
        # Sidekiq). Not covered: ActiveJob retry_on re-enqueues (a new job each time).
        def retry_number(job)
          job["retry_count"] ? job["retry_count"].to_i + 1 : nil
        end

        # Sanitize the job's arguments. Sidekiq stores them in
        # `job["args"]`. When the job is wrapped by ActiveJob, the
        # outer args is a single-element array containing an
        # ActiveJob payload whose `arguments` key holds the actual
        # user-passed args — unwrap that so the dashboard shows the
        # arguments the user wrote, not the ActiveJob plumbing.
        def extract_arguments(job)
          raw = job["args"]
          return nil if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)

          # ActiveJob+Sidekiq: args == [{"job_class"=>..., "arguments"=>[...], ...}]
          if raw.is_a?(Array) && raw.size == 1 && raw.first.is_a?(Hash) && raw.first.key?("arguments")
            raw = raw.first["arguments"]
            return nil if raw.nil? || (raw.respond_to?(:empty?) && raw.empty?)
          end

          EzLogsAgent::Sanitizer.sanitize_args(raw)
        rescue StandardError => e
          EzLogsAgent::Logger.debug("[JobCapturer::ServerMiddleware] argument extraction failed: #{e.class}")
          nil
        end

        # Resolves the human-meaningful job class name, unwrapping the
        # ActiveJob+Sidekiq adapter when present.
        #
        # @param worker [Object] The worker instance Sidekiq is running
        # @param job [Hash] The Sidekiq job payload
        # @return [String] The class name to record on the event
        def resolve_job_class(worker, job)
          job["display_class"] || job["wrapped"] || worker.class.name
        end

        # Checks if worker class is in the excluded list.
        #
        # Exclusion is matched against the same name that lands in
        # source_data, so users can list either the Sidekiq worker class
        # or the underlying ActiveJob class — whichever they actually own.
        #
        # @param worker [Object] The worker instance
        # @param job [Hash] The Sidekiq job payload (optional; defaults to {})
        # @return [Boolean] true if excluded, false otherwise
        def excluded_job_class?(worker, job = {})
          excluded = EzLogsAgent.configuration.all_excluded_job_classes
          [worker.class.name, job["wrapped"], job["display_class"]].compact.any? { |name| excluded.include?(name) }
        rescue StandardError
          false
        end
      end
    end
  end
end
