# frozen_string_literal: true

module EzLogsAgent
  module Middleware
    # Rack middleware for capturing HTTP requests as Events.
    #
    # Responsibilities:
    # - Wrap request lifecycle
    # - Measure duration
    # - Extract HTTP metadata
    # - Build Events via EventBuilder
    # - Push Events into Buffer
    # - Never crash host application
    #
    # This middleware is purely additive and defensive.
    # It NEVER swallows exceptions from downstream.
    class HttpRequest
      def initialize(app)
        @app = app
      end

      # Warden's before_logout (Railtie): remember the user Warden is signing out (its own object, no
      # fetch, no app code run), the first one of the request. The end-of-request read uses it only when
      # the app's actor hook then finds no one. Never raises; never changes the sign-out.
      SIGNED_OUT_KEY = :ezlogs_signed_out_user

      # Warden's after_set_user (Railtie): someone was signed in during this request (sign_in?). Sent as
      # source_data signed_in: true, the proof EZLogs needs to read a request as "Signed in" (Devise
      # without trackable writes no row that proves it).
      SIGNED_IN_KEY = :ezlogs_signed_in

      # A sign-in, not a session read: never Warden's :fetch (every signed-in request), a stateless one
      # (store: false, an API token checked on each call) or a remembered session resumed by its cookie
      # (Devise's rememberable strategy). Devise's sign_in of the user already signed in sets nothing.
      def self.sign_in?(auth, opts)
        opts ||= {}
        return false if opts[:event] == :fetch || opts[:store] == false

        strategy = auth.winning_strategy if opts[:event] == :authentication && auth.respond_to?(:winning_strategy)
        !(strategy.respond_to?(:key) && strategy.key.to_s == "rememberable")
      rescue StandardError
        false
      end

      def self.note_signed_in
        RequestStore.store[SIGNED_IN_KEY] = true if EzLogsAgent::Correlation.current
      rescue StandardError
        nil
      end

      # Warden's after_set_user (Railtie). A session read (:fetch) that found someone means the request
      # began signed in: a later sign_in in it is a switch into another account (an admin impersonating,
      # an account switcher), never this person's sign-in.
      SESSION_USER_KEY = :ezlogs_session_user

      def self.note_set_user(auth, opts)
        return unless EzLogsAgent::Correlation.current

        if (opts || {})[:event] == :fetch
          RequestStore.store[SESSION_USER_KEY] = true
        elsif !RequestStore.store[SESSION_USER_KEY] && sign_in?(auth, opts)
          note_signed_in
        end
      rescue StandardError
        nil
      end

      # Only a sign-out the person asked for: a sessions controller's destroy, or a sign-out / log-out
      # route. A logout Warden forces inside another request (an expired session, a locked account)
      # is no one's sign-out action, so it names no one.
      SIGN_OUT_PATH = %r{/(sign|log)[_-]?out\b}i

      def self.note_signed_out_user(user, scope, env = nil, default_scope = nil)
        return unless user && EzLogsAgent::Correlation.current && sign_out_request?(env)

        RequestStore.store[SIGNED_OUT_KEY] ||= [user, scope, default_scope]
      rescue StandardError
        nil
      end

      # Devise's account actions only the account's holder does, signed in or not: signing up (a sign-up that
      # waits for its email confirmation signs no one in), the email confirmation link, the password reset and
      # unlock links (their tokens prove the holder). { controller name => action }.
      ACCOUNT_HOLDER_ACTIONS = { "registrations" => "create", "confirmations" => "show", "passwords" => "update",
                                 "unlocks" => "show" }.freeze

      # The account such a request made or proved, as [user, scope, default scope] (the sign-out tuple the
      # hook is asked about); nil unless it went through: a Devise controller, a 2xx/3xx, the account saved
      # with no errors (a refused form, a used or expired link carry errors), a confirmation confirmed.
      def self.account_holder(env, controller, status)
        return nil unless defined?(::DeviseController) && controller.is_a?(::DeviseController)
        return nil unless status.to_i.between?(200, 399)

        params = env["action_dispatch.request.path_parameters"] || {}
        name = params[:controller].to_s.split("/").last
        return nil unless name && ACCOUNT_HOLDER_ACTIONS[name] == params[:action].to_s

        user = controller.send(:resource)
        return nil unless user.respond_to?(:persisted?) && user.persisted? && user.respond_to?(:errors) && user.errors.empty?
        return nil if name == "confirmations" && user.respond_to?(:confirmed?) && !user.confirmed?

        [user, controller.send(:resource_name), (::Devise.default_scope if defined?(::Devise) && ::Devise.respond_to?(:default_scope))]
      rescue StandardError
        nil
      end

      def self.sign_out_request?(env)
        return false unless env.is_a?(Hash)

        params = env["action_dispatch.request.path_parameters"] || {}
        (params[:action].to_s == "destroy" && params[:controller].to_s.end_with?("sessions")) ||
          env["PATH_INFO"].to_s.match?(SIGN_OUT_PATH)
      end

      # The app's controller as its actor hook sees it. With Warden (Devise), current_user and
      # current_<scope> answer only a user the request already knows: the one the app resolved
      # (@current_user / @current_<scope>), else the session's, read without Warden's callbacks.
      # They never authenticate: after the response, signing someone in (rememberable), writing
      # trackable stamps, extending a timeout or a `throw :warden` would change the app's request.
      # After a sign-out they answer the user Warden signed out. `send`, `public_send` and `try` go
      # through the same answers. Everything else goes to the real controller, whose own Warden
      # readers answer the same way while the hook runs (guard), so an app method that calls
      # current_user itself never authenticates either.
      class HookController < BasicObject
        def initialize(controller, warden, signed_out: nil)
          @controller = controller
          @warden = warden
          @signed_out = signed_out # [user, scope, default_scope]
        end

        def respond_to?(name, include_all = false) = !reader_scope(name).nil? || @controller.respond_to?(name, include_all)

        def respond_to_missing?(name, include_all = false) = respond_to?(name, include_all)

        def send(name, *args, &block) = dispatch(name, args, block)

        def public_send(name, *args, &block) = dispatch(name, args, block)

        def method_missing(name, *args, &block) = dispatch(name, args, block)

        private

        def dispatch(name, args, block)
          scope = reader_scope(name)
          return answer(scope) if scope && args.empty?
          # `controller.try(:current_user)`: the same reader, never the app's own call into Warden.
          if (name == :try || name == :try!) && args.length == 1 && block.nil? && (scope = reader_scope(args.first))
            return answer(scope)
          end

          @controller.__send__(name, *args, &block)
        end

        # The sign-in readers Warden answers: current_<scope> for a Devise scope (current_user,
        # current_admin), or current_user alone without Devise. Any other current_* (an app's
        # current_tenant, current_account) is the app's own method, forwarded untouched.
        def reader_scope(name)
          match = /\Acurrent_([a-z_]+)\z/.match(name.to_s)
          return nil unless match

          scope = match[1].to_sym
          known = if defined?(::Devise) && ::Devise.respond_to?(:mappings)
                    ::Devise.mappings.key?(scope)
                  else
                    scope == :user
                  end
          known ? scope : nil
        rescue ::StandardError
          nil
        end

        # One answer per scope: the controller's guarded reader when guard set one (it remembers it).
        def answer(scope)
          reader = :"current_#{scope}"
          return @controller.__send__(reader) if @guarded&.include?(reader)

          resolved_user(scope)
        end

        def guarded=(readers)
          @guarded = readers
        end

        # app_reader: the app's own reader method, when the controller's is guarded (guard).
        def resolved_user(scope, app_reader = nil)
          if @signed_out
            user, out_scope, default_scope = @signed_out
            same = scope == (out_scope || :user).to_sym ||
                   (scope == :user && (out_scope.nil? || out_scope.to_s == (default_scope || :user).to_s))
            return same ? user : nil
          end
          # The app resolved it this request (Devise memoizes @current_<scope>): its own reader
          # then only returns that, with the app's semantics (an impersonation gem's override).
          reader = :"current_#{scope}"
          if @controller.instance_variable_defined?(:"@#{reader}") && @controller.respond_to?(reader, true)
            return app_reader ? app_reader.call : @controller.__send__(reader)
          end

          @warden.user(scope: scope, run_callbacks: false)
        rescue ::StandardError
          nil
        end

        public

        # Runs the block with the hook's view of the controller, and with the real controller's
        # Warden readers answering the same way for as long as the block runs: an app method that
        # calls current_user itself (a devise_group reader such as current_blogger, an app's
        # current_account = current_user&.account, user_signed_in?) never authenticates either.
        # Each reader is resolved on first use, once; the controller is restored afterwards.
        def self.guard(controller, warden, signed_out: nil)
          seen = new(controller, warden, signed_out: signed_out)
          guarded = []
          begin
            seen.__send__(:reader_scopes).each do |scope|
              reader = :"current_#{scope}"
              next unless controller.respond_to?(reader, true)
              next if controller.singleton_methods(false).include?(reader)

              app_reader = controller.method(reader)
              resolved = false
              value = nil
              controller.define_singleton_method(reader) do
                unless resolved
                  resolved = true
                  value = seen.__send__(:resolved_user, scope, app_reader)
                end
                value
              end
              guarded << reader
            end
          rescue ::StandardError
            nil # the proxy alone still answers the hook's own calls
          end
          seen.__send__(:guarded=, guarded)
          yield seen
        ensure
          guarded&.each do |reader|
            controller.singleton_class.__send__(:remove_method, reader)
          rescue ::StandardError
            nil
          end
        end

        private

        # Every scope whose reader is Warden's: Devise's mappings, or :user without Devise.
        def reader_scopes
          if defined?(::Devise) && ::Devise.respond_to?(:mappings)
            ::Devise.mappings.keys.map(&:to_sym)
          else
            [:user]
          end
        rescue ::StandardError
          [:user]
        end
      end

      # Rack interface: call(env)
      # @param env [Hash] Rack environment
      # @return [Array] Rack response tuple [status, headers, body]
      def call(env)
        # An excluded path captures nothing at all, its database writes and job enqueues included.
        return EzLogsAgent::Correlation.excluding { @app.call(env) } if excluded_path?(env)
        # Skip capturing if HTTP capture is disabled
        return @app.call(env) unless should_capture?(env)

        # Generate correlation_id at request entry
        # This establishes the correlation context for all downstream operations
        # (model callbacks, job enqueues, nested service calls, etc.)
        setup_correlation(env)
        EzLogsAgent::OwnHosts.note_request(env) # its own calls back to itself keep the action
        EzLogsAgent::RenderedTemplate.reset
        EzLogsAgent::FilteredReads.start(env["REQUEST_METHOD"], env["QUERY_STRING"])
        EzLogsAgent::IgnoredFields.start(WRITE_METHODS.include?(env["REQUEST_METHOD"]))

        start_time = current_time_ms
        status = nil
        exception = nil
        graphql_response_errors = nil

        begin
          # Call downstream app. Devise / Warden stop a request that needs a sign-in with
          # `throw :warden` (caught by Warden outside this middleware): caught here only to note it,
          # then thrown on with the same value, so the app behaves exactly the same.
          finished = false
          headers = body = nil
          thrown = catch(:warden) do
            status, headers, body = @app.call(env)
            finished = true
            nil
          end
          unless finished
            status = 401
            exception = :sign_in_required
            throw :warden, thrown
          end

          # SAFETY CRITICAL: We NEVER touch, modify, reassign, or interfere with
          # the response body in any way. The body variable flows through untouched.
          #
          # For GraphQL error detection, we use a READ-ONLY extraction that:
          # - Never reassigns the body variable
          # - Never calls any methods on the body object
          # - Only reads if body is a plain Array of plain Strings (already buffered)
          # - Returns nil on ANY doubt
          #
          # This sacrifices some error detection for absolute safety.
          if graphql_request?(env) && status == 200
            graphql_response_errors = safely_read_graphql_errors(body)
          end

          [status, headers, body]
        rescue Exception => e # rubocop:disable Lint/RescueException
          # Capture exception but re-raise after: any exception, also one outside StandardError
          # (Rack::Timeout's), so a request that never finished is never recorded as a success.
          exception = e
          raise
        ensure
          # Extract actor after request completes (when controller context is available)
          # This sets Actor.current for inclusion in event context
          extract_and_set_actor(env, status: status)

          # Always capture event (success or failure)
          capture_event(env, start_time, status, exception, graphql_response_errors)

          # Clean up correlation and actor context after request completes
          clear_correlation
          clear_actor
        end
      end

      private

      PWA_CONTROLLER = "Rails::PwaController"

      def browser_plumbing?(env)
        controller = env["action_controller.instance"]
        !controller.nil? && controller.class.name == PWA_CONTROLLER
      rescue StandardError
        false
      end

      # A prefetch or prerender: Turbo sends X-Sec-Purpose (a page's fetch can't set Sec-Purpose),
      # browsers Sec-Purpose or Purpose. Only reads: a write is never speculative.
      SPECULATIVE = /prefetch|prerender/i
      def speculative?(env)
        %w[GET HEAD].include?(env["REQUEST_METHOD"]) &&
          [env["HTTP_SEC_PURPOSE"], env["HTTP_X_SEC_PURPOSE"], env["HTTP_PURPOSE"], env["HTTP_X_PURPOSE"]].any? { |v| v.to_s.match?(SPECULATIVE) }
      end

      # Never from a page the app excluded (that page is not captured), nor from a page the browser
      # prerenders out of sight (its own requests would "prove" a page no one opened).
      def same_site_referer(env)
        referer = env["HTTP_REFERER"].to_s
        return nil if referer.empty? || referer.length > 2048
        return nil if [env["HTTP_SEC_PURPOSE"], env["HTTP_PURPOSE"]].any? { |v| v.to_s.match?(/prerender/i) }

        uri = URI.parse(referer)
        return nil unless uri.host && %w[http https].include?(uri.scheme) && uri.host.casecmp?(Rack::Request.new(env).host.to_s)

        path = uri.path.to_s.empty? ? "/" : uri.path
        path unless EzLogsAgent.configuration.all_excluded_paths.any? { |pattern| path_matches?(path, pattern) }
      rescue StandardError
        nil
      end

      # Determine if request should be captured
      # @param env [Hash] Rack environment
      # @return [Boolean]
      def should_capture?(env)
        return false unless capture_enabled?
        true
      rescue => e
        log_error("should_capture? failed: #{e.class}")
        false # Fail closed: don't capture if decision logic crashes
      end

      # Check if HTTP capture is enabled
      # @return [Boolean]
      # Off when the Railtie found the configuration invalid (EzLogsAgent.active?): the request only
      # passes through, nothing is buffered or logged.
      def capture_enabled?
        EzLogsAgent.active? && EzLogsAgent.configuration.capture_http
      rescue
        false # Defensive: assume disabled if config unavailable
      end

      # Check if request path is excluded
      # Uses all_excluded_paths which combines defaults with user-configured
      # Supports both exact match and prefix match (paths ending with *)
      # Also checks file extensions (e.g., .js, .css, .png)
      # @param env [Hash] Rack environment
      # @return [Boolean]
      def excluded_path?(env)
        path = env["PATH_INFO"] || ""

        # Check path patterns first
        all_excluded = EzLogsAgent.configuration.all_excluded_paths
        return true if all_excluded.any? { |pattern| path_matches?(path, pattern) }
        return true if %w[GET HEAD].include?(env["REQUEST_METHOD"]) &&
                       EzLogsAgent::Configuration::DEFAULT_EXCLUDED_AUTH_PAGES.any? { |pattern| path_matches?(path, pattern) }

        # Check file extensions
        return true if excluded_extension?(path)

        false
      rescue => e
        log_error("excluded_path? failed: #{e.class}")
        false # Defensive: don't exclude if check fails
      end

      # Check if path matches an exclusion pattern
      # @param path [String] Request path
      # @param pattern [String] Exclusion pattern
      # Supports:
      #   - Exact match: "/favicon.ico"
      #   - Prefix match: "/rails/active_storage*"
      #   - Suffix match: "*/logout" (matches /admin/logout, /logout)
      #   - Contains match: "*/logout*" (matches /admin/logout, /logout/callback)
      # @return [Boolean]
      def path_matches?(path, pattern)
        starts_with_star = pattern.start_with?("*")
        ends_with_star = pattern.end_with?("*")

        if starts_with_star && ends_with_star
          # Contains match: "*/logout*" matches any path containing "/logout"
          middle = pattern[1..-2] # Remove both *s
          path.include?(middle)
        elsif starts_with_star
          # Suffix match: "*/logout" matches paths ending with "/logout"
          suffix = pattern[1..-1] # Remove leading *
          path.end_with?(suffix)
        elsif ends_with_star
          # Prefix match: "/rails/active_storage*" matches "/rails/active_storage/..."
          path.start_with?(pattern.chomp("*"))
        else
          # Exact match
          path == pattern
        end
      end

      # Check if path has an excluded file extension
      # @param path [String] Request path
      # @return [Boolean]
      def excluded_extension?(path)
        return false if path.nil? || path.empty?

        # Get extensions to check
        extensions = EzLogsAgent::Configuration::DEFAULT_EXCLUDED_EXTENSIONS

        # Check if path ends with any excluded extension
        extensions.any? { |ext| path.end_with?(ext) }
      rescue => e
        log_error("excluded_extension? failed: #{e.class}")
        false
      end

      # Capture event and push to buffer
      # @param env [Hash] Rack environment
      # @param start_time [Integer] Request start time (ms)
      # @param status [Integer, nil] HTTP status code
      # @param exception [Exception, nil] Exception if raised
      # @param graphql_response_errors [String, nil] GraphQL errors from response body
      # @return [void]
      def capture_event(env, start_time, status, exception, graphql_response_errors = nil)
        # The browser fetching the app's web manifest or service worker (Rails' PWA routes): no one's action.
        return if browser_plumbing?(env)

        duration_ms = current_time_ms - start_time
        status ||= answered_status(exception)
        outcome, error_message = determine_outcome(status, exception, graphql_response_errors)
        outcome, error_message = refused_form(env, status, outcome, error_message)
        outcome, error_message = refused_redirect(env, status, outcome, error_message)
        outcome, error_message = refused_invalid(env, status, outcome, error_message)
        error_message = with_validation_reason(status, outcome, error_message)
        refused_reason = refused_before_crash(env, status, outcome)

        # Convert start_time (ms) to Time object for EventBuilder
        # This ensures events are timestamped at START, not completion
        start_timestamp = Time.at(start_time / 1000.0).utc

        event = build_event(
          env: env,
          status: status,
          duration_ms: duration_ms,
          outcome: outcome,
          error_message: error_message,
          timestamp: start_timestamp,
          refused_reason: refused_reason
        )

        EzLogsAgent::Buffer.push(event) if event
      rescue => e
        # NEVER crash host app, even if event capture fails
        log_error("capture_event failed: #{e.class}")
      end

      # An exception that escaped the app is answered by Rails with the status its rescue_responses give it, the
      # app's own config included (RecordInvalid 422, RecordNotFound 404): what the person got. nil for a crash (500)
      # or outside Rails.
      def answered_status(exception)
        return nil unless exception && defined?(::ActionDispatch::ExceptionWrapper)

        code = ::ActionDispatch::ExceptionWrapper.status_code_for_exception(exception.class.name)
        code == 500 ? nil : code
      rescue StandardError
        nil
      end

      # Build Event hash via EventBuilder
      # @param env [Hash] Rack environment
      # @param status [Integer, nil] HTTP status code
      # @param duration_ms [Integer] Request duration
      # @param outcome [String] "success" or "failure"
      # @param error_message [String, nil] Error message if failure
      # @param timestamp [Time] Request start time
      # @return [Hash, nil] Event hash or nil if build fails or should be skipped
      def build_event(env:, status:, duration_ms:, outcome:, error_message:, timestamp:, refused_reason: nil)
        # A page the browser loaded in case it is opened (Turbo 8 prefetches a link on hover, browsers
        # prefetch or prerender): sent as prefetch: true. When the person then clicks, Turbo shows this
        # very response and asks the app nothing more, so this is the visit's only request; EZLogs keeps
        # it as a visit only once the person's next request comes from that page (its referer). Only for
        # someone signed in (the proof is per person). A sign-out Warden did during it (a prefetched
        # GET /logout link) is no maybe: recorded as it is. Its writes, if any, are recorded either way.
        prefetch = speculative?(env) && !(defined?(RequestStore) && RequestStore.store[SIGNED_OUT_KEY])
        return nil if prefetch && EzLogsAgent::Actor.current.nil?

        source_data = extract_source_data(env, status)

        # Skip if source_data indicates this request should not be captured
        return nil if source_data == :skip

        source_data[:prefetch] = true if prefetch
        source_data[:refused_reason] = refused_reason if refused_reason
        ignored = ignored_fields(outcome)
        source_data[:ignored_fields] = ignored if ignored

        EzLogsAgent::EventBuilder.build(
          source_type: "http_request",
          source_data: source_data,
          outcome: outcome,
          correlation_id: current_correlation_id,
          resource_ids: [],
          context: extract_context,
          duration_ms: duration_ms,
          error_message: error_message,
          timestamp: timestamp
        )
      rescue => e
        log_error("build_event failed: #{e.class}")
        nil # Return nil if event construction fails
      end

      # Extract source_data hash from Rack env
      # @param env [Hash] Rack environment
      # @param status [Integer, nil] HTTP status code
      # @return [Hash]
      def extract_source_data(env, status)
        secrets = secret_path_values(env)
        base_data = {
          method: env["REQUEST_METHOD"],
          path: without_secrets(env["PATH_INFO"], secrets),
          status_code: status,
          controller: extract_controller(env),
          action: extract_action(env),
          route: extract_route(env),
          format: extract_format(env),
          user_agent: env["HTTP_USER_AGENT"],
          remote_ip: extract_remote_ip(env)
        }

        # Add GraphQL metadata if this is a GraphQL request
        graphql_data = extract_graphql_metadata(env)

        # Skip capturing GraphQL queries
        return :skip if graphql_data == :skip

        if graphql_data
          graphql_data[:graphql_variables] = host_filtered(env, graphql_data[:graphql_variables]) if graphql_data[:graphql_variables]
          base_data.merge!(graphql_data)
        else
          # For non-GraphQL requests, capture request params
          # - GET requests: query string params
          # - POST/PATCH/PUT/DELETE: body params
          rest_params = extract_rest_params(env)
          base_data[:request_params] = host_filtered(env, rest_params) if rest_params
        end

        # The page of this app the request came from, as a path (never its query, never another site's):
        # how EZLogs knows a prefetched page was opened (see build_event).
        from = same_site_referer(env)
        referer = without_secrets(from, secrets | referer_secret_values(env, from))
        base_data[:referer] = referer if referer

        # How many records a read narrowed by its query parameters found (FilteredReads): a filter that found nothing.
        filtered = EzLogsAgent::FilteredReads.taken
        base_data[:filtered_reads] = filtered if filtered && base_data[:request_params]

        base_data[:signed_in] = true if defined?(RequestStore) && RequestStore.store[SIGNED_IN_KEY]
        # Warden signed someone out on a sign-out route (note_signed_out_user): the proof a request
        # signed out, whatever its method (a GET /logout link included).
        base_data[:signed_out] = true if defined?(RequestStore) && RequestStore.store[SIGNED_OUT_KEY]
        base_data.compact # Remove nil values
      rescue => e
        log_error("extract_source_data failed: #{e.class}")
        {} # Return empty hash if extraction fails
      end

      # The values of the request's secret path parameters ("/rooms/2/:bot_key/messages", "/password_resets/:token"):
      # a parameter is a secret in the path exactly when it would be in a form (the agent's own list, the app's
      # filter_parameters), or when its name ends in the word "key" (Rails' default `:_key`). A parameter named as an
      # id ("id", "author_id") is a record's id, which titles read, whatever word it contains; a signed id is not.
      # @param env [Hash] Rack environment
      # @return [Array<String>]
      def secret_path_values(env, params = env["action_dispatch.request.path_parameters"])
        return [] unless params.is_a?(Hash)

        params.filter_map do |name, value|
          name = name.to_s
          next if ROUTING_PARAMS.include?(name) || (name.match?(EzLogsAgent::Sanitizer::ID_KEY) && !name.match?(SIGNED_NAME)) ||
                  !value.is_a?(String) || value.empty?

          value if secret_path_param?(env, name, value)
        end
      rescue StandardError => e
        log_error("secret_path_values failed: #{e.class}")
        []
      end

      # The secret path parameters of the page the request came from, by the app's own routes: "/join/<code>" is the
      # referer of every request made from the join page, whose own route has no code. Only the routes with a secret
      # parameter are tried (secret_routes), by their path pattern alone: text matching, never the app's own
      # constraint code, and nothing at all in an app without such a route. Empty when none matches.
      def referer_secret_values(env, path)
        return [] unless path

        routes = secret_routes(env)
        return [] if routes.empty?

        script = env["SCRIPT_NAME"].to_s
        path = path.delete_prefix(script) if !script.empty? && path.start_with?("#{script}/")
        # Every matching route's secrets: verbs and constraints are not read, so overlapping routes only hide more.
        routes.flat_map do |route, names|
          match = route.path.match(path) or next []
          found = match.names.zip(match.captures).to_h
          names.filter_map { |name| (v = found[name]).is_a?(String) && !v.empty? ? Rack::Utils.unescape_path(v) : nil }
        end.uniq
      rescue StandardError
        []
      end

      # [[route, secret param names]] of the app's routes (engines' own routes are not read), built once and again
      # when the routes are redrawn (a reload in development empties and refills the same set). Names by the same
      # rules as a request's own path parameters, judged by name: a filter_parameters lambda that judges the value
      # is not asked here. A route that cannot be read is skipped; the list is kept either way.
      def secret_routes(env)
        return [] unless defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application

        set = ::Rails.application.routes.routes
        key = [set.object_id, set.length, set.last.object_id]
        cached = @secret_routes
        return cached[1] if cached && cached[0] == key

        list = set.filter_map do |route|
          names = route.path.names.reject { |name| ROUTING_PARAMS.include?(name) }.select do |name|
            !(name.match?(EzLogsAgent::Sanitizer::ID_KEY) && !name.match?(SIGNED_NAME)) && secret_path_param?(env, name, "x")
          end
          [route, names] if names.any?
        rescue StandardError
          nil
        end
        @secret_routes = [key, list]
        list
      rescue StandardError
        []
      end

      ROUTING_PARAMS = %w[controller action format].freeze
      KEY_NAME = /[a-z0-9]_key\z|[a-z0-9]Key\z/
      # Rails' signed id (`find_signed`, ":signed_id") is a token, not a record's id.
      SIGNED_NAME = /(?:\A|_)signed(?:_|\z)|signed[A-Z]/
      # A code in an address grants something: an invite or join code ("/join/:join_code"), a share or referral
      # code. Masked whatever its word; a harmless one ("country_code") only loses its value.
      CODE_NAME = /(?:\A|_)code\z|[a-z0-9]Code\z/

      def secret_path_param?(env, name, value)
        return true if EzLogsAgent::SensitivePatterns.match?(name) || name.match?(KEY_NAME) || name.match?(SIGNED_NAME) ||
                       name.match?(CODE_NAME)

        filters = env["action_dispatch.parameter_filter"]
        filters.is_a?(Array) && filters.any? && parameter_filter_for(filters).filter(name => value)[name] != value
      end

      # A path ("/rooms/2/4-Xq7…/messages", or the referer's) with each whole segment equal to one of the secret
      # values masked.
      def without_secrets(path, secrets)
        return path if secrets.empty? || !path.is_a?(String)

        path.split("/", -1).map { |seg| secrets.include?(Rack::Utils.unescape_path(seg)) ? EzLogsAgent::Sanitizer::MASK : seg }.join("/")
      rescue StandardError => e
        log_error("without_secrets failed: #{e.class}")
        path
      end

      # Extract Rails controller name (if available)
      # @param env [Hash] Rack environment
      # @return [String, nil]
      def extract_controller(env)
        return nil unless env["action_dispatch.request.path_parameters"]

        env["action_dispatch.request.path_parameters"][:controller]
      end

      # The route pattern the request matched, as `bin/rails routes` prints it ("/stories/:id/upvote(.:format)"):
      # it tells EZLogs which path segments are ids. Rails 7.1+; nil before, or when no route matched.
      # @param env [Hash] Rack environment
      # @return [String, nil]
      def extract_route(env)
        pattern = env["action_dispatch.route_uri_pattern"]
        pattern ||= env["action_dispatch.route"]&.path&.spec&.to_s if env["action_dispatch.route"].respond_to?(:path)
        pattern if pattern.is_a?(String) && pattern.start_with?("/")
      rescue StandardError
        nil
      end

      # Extract Rails action name (if available)
      # @param env [Hash] Rack environment
      # @return [String, nil]
      def extract_action(env)
        return nil unless env["action_dispatch.request.path_parameters"]

        env["action_dispatch.request.path_parameters"][:action]
      end

      # Extract format (json, html, etc.) if available
      # @param env [Hash] Rack environment
      # @return [String, nil]
      def extract_format(env)
        # Try Rails format first
        if env["action_dispatch.request.path_parameters"]
          format = env["action_dispatch.request.path_parameters"][:format]
          return format if format
        end

        # Fallback to CONTENT_TYPE parsing
        content_type = env["CONTENT_TYPE"]
        return "json" if content_type&.include?("json")
        return "xml" if content_type&.include?("xml")

        nil
      end

      # Extract remote IP address
      # @param env [Hash] Rack environment
      # @return [String, nil]
      def extract_remote_ip(env)
        # Check X-Forwarded-For first (proxy scenarios)
        if env["HTTP_X_FORWARDED_FOR"]
          return env["HTTP_X_FORWARDED_FOR"].split(",").first&.strip
        end

        # Fallback to REMOTE_ADDR
        env["REMOTE_ADDR"]
      end

      # Extract GraphQL metadata from request body (if applicable)
      # @param env [Hash] Rack environment
      # @return [Hash, nil] GraphQL metadata or nil if not a GraphQL request
      # @return [:skip] Special return value indicating request should not be captured
      def extract_graphql_metadata(env)
        # Only process POST requests to /graphql path
        return nil unless env["REQUEST_METHOD"] == "POST"
        return nil unless graphql_path?(env["PATH_INFO"])

        # Read request body
        body = read_request_body(env)
        return nil if body.nil? || body.empty?

        # Parse JSON body
        parsed = JSON.parse(body)
        return nil unless parsed.is_a?(Hash)

        query_string = parsed["query"]
        operation_name = parsed["operationName"]

        # If operationName not provided, try to extract from query string
        # e.g., "query blueprints($ids: [ID!]) { ... }" → "blueprints"
        operation_name ||= extract_operation_name_from_query(query_string)

        # Check if operation is excluded (introspection, etc.)
        return :skip if excluded_graphql_operation?(operation_name)

        # Extract GraphQL operation details from query string
        operation_type = infer_operation_type(query_string)

        # If we couldn't determine type from query, infer from operation name
        operation_type ||= infer_operation_type_from_name(operation_name)

        # Extract and sanitize GraphQL variables
        variables = sanitize_graphql_variables(parsed["variables"])

        # Capture all GraphQL operations (queries, mutations, subscriptions)
        # Server-side significance classification handles filtering in the UI
        {
          graphql_operation: operation_name || "anonymous",
          graphql_type: operation_type,
          graphql_variables: variables,
          graphql_field: EzLogsAgent::GraphqlRootField.of(query_string, parsed["operationName"])
        }.compact
      rescue JSON::ParserError => e
        log_error("extract_graphql_metadata JSON parse failed: #{e.class}")
        nil
      rescue => e
        log_error("extract_graphql_metadata failed: #{e.class}")
        nil
      end

      # Extract params from REST requests
      # - GET requests: query string params
      # - POST/PATCH/PUT/DELETE: body params
      #
      # @param env [Hash] Rack environment
      # @return [Hash, nil] Sanitized request params or nil
      def extract_rest_params(env)
        method = env["REQUEST_METHOD"]

        # Skip GraphQL calls (handled separately): a POST, or a GET carrying its query in the URL. A
        # page that only has a `graphql` segment (/tags/graphql?page=2) keeps its params.
        if graphql_path?(env["PATH_INFO"]) &&
           (method == "POST" || (Rack::Utils.parse_query(env["QUERY_STRING"].to_s).keys & GRAPHQL_PARAMS).any?)
          return nil
        end
        # Inbound email (Action Mailbox ingresses): the params are the whole raw email (people's
        # messages, attachments). The request is recorded; the email never is.
        return nil if env["PATH_INFO"].to_s.start_with?("/rails/action_mailbox/")

        if method == "GET"
          extract_query_string_params(env)
        elsif %w[POST PATCH PUT DELETE].include?(method)
          extract_body_params(env)
        end
      rescue => e
        log_error("extract_rest_params failed: #{e.class}")
        nil
      end

      # Extract and sanitize query string params for GET requests
      # @param env [Hash] Rack environment
      # @return [Hash, nil] Sanitized query params or nil
      def extract_query_string_params(env)
        query_string = env["QUERY_STRING"]
        return nil if query_string.nil? || query_string.empty?

        # Parse query string using Rack's utility
        params = Rack::Utils.parse_nested_query(query_string)
        return nil if params.empty?

        sanitize_rest_params(params)
      rescue => e
        log_error("extract_query_string_params failed: #{e.class}")
        nil
      end

      # Extract body params from mutation requests (POST, PATCH, PUT, DELETE)
      #
      # Tries multiple sources in order:
      # 1. Rack form hash (for form-encoded submissions)
      # 2. JSON body parsing (for API requests)
      # The app's own filter_parameters is applied after (host_filtered).
      #
      # @param env [Hash] Rack environment
      # @return [Hash, nil] Sanitized request params or nil
      def extract_body_params(env)
        # Try Rack's parsed form data (for form submissions)
        params = extract_rack_form_params(env)
        return sanitize_rest_params(params) if params && !params.empty?

        # Fallback: parse JSON body if Content-Type is JSON
        params = extract_json_body_params(env)
        return sanitize_rest_params(params) if params && !params.empty?

        nil
      rescue => e
        log_error("extract_body_params failed: #{e.class}")
        nil
      end

      # Extract params from Rack's form hash (for form-encoded submissions)
      # @param env [Hash] Rack environment
      # @return [Hash, nil]
      def extract_rack_form_params(env)
        # Rack stores parsed form data in this key
        params = env["rack.request.form_hash"]
        return nil unless params.is_a?(Hash)
        return nil if params.empty?

        # Remove Rails internal params
        params = params.except("controller", "action", "format", "authenticity_token", "_method")
        params.empty? ? nil : params
      rescue => e
        log_error("extract_rack_form_params failed: #{e.class}")
        nil
      end

      # Extract params from JSON body
      # @param env [Hash] Rack environment
      # @return [Hash, nil]
      def extract_json_body_params(env)
        content_type = env["CONTENT_TYPE"].to_s
        return nil unless content_type.include?("json")

        body = read_request_body(env)
        return nil if body.nil? || body.empty?

        parsed = JSON.parse(body)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError => e
        log_error("extract_json_body_params JSON parse failed: #{e.class}")
        nil
      rescue => e
        log_error("extract_json_body_params failed: #{e.class}")
        nil
      end

      # The app's own `filter_parameters` (Rails puts it in every request's env): whatever the app told
      # Rails to hide from its logs (`:email`, `/\Acode\z/`, `:otp`, its own names) is hidden here too,
      # as `[FILTERED]`, on top of the agent's own list. Without Rails, or with no filters, unchanged.
      def host_filtered(env, params)
        filters = env["action_dispatch.parameter_filter"]
        return params unless params.is_a?(Hash) && filters.is_a?(Array) && filters.any?

        parameter_filter_for(filters).filter(params)
      rescue LoadError, StandardError => e
        log_error("host_filtered failed: #{e.class}")
        nil # never send params the app's filter could not be applied to
      end

      # One compiled filter per filter list (Rails hands every request the same array).
      def parameter_filter_for(filters)
        cached = @parameter_filter
        return cached[1] if cached && cached[0].equal?(filters)

        require "active_support/parameter_filter" unless defined?(ActiveSupport::ParameterFilter)
        ActiveSupport::ParameterFilter.new(filters).tap { |f| @parameter_filter = [filters, f] }
      end

      # Sanitize REST params (reuses GraphQL sanitization logic)
      # @param params [Hash] Request params
      # @return [Hash, nil]
      def sanitize_rest_params(params)
        return nil if params.nil? || !params.is_a?(Hash) || params.empty?

        # Remove Rails internal params if present
        params = params.except("controller", "action", "format", "authenticity_token")
        return nil if params.empty?

        # A generated token sent under a plain name ("invitation" => "779b08…") is a secret all the same.
        params.each_with_object({}) do |(key, value), result|
          result[key] = EzLogsAgent::Sanitizer.mask_generated_tokens(sanitize_variable_value(key, value), key)
        end
      rescue => e
        log_error("sanitize_rest_params failed: #{e.class}")
        nil
      end

      # Check if path indicates a GraphQL endpoint
      # @param path [String] Request path
      # @return [Boolean]
      # A `graphql` path segment anywhere: /graphql, /api/graphql, /api/v1/graphql, /admin/graphql/batch.
      def graphql_path?(path)
        return false if path.nil?

        path.split("/").include?("graphql")
      end

      # Check if request is a GraphQL POST request
      # Used to determine if we should inspect response body for errors
      # @param env [Hash] Rack environment
      # @return [Boolean]
      # A GraphQL call in a GET's URL (a query, or a persisted query's variables and extensions).
      GRAPHQL_PARAMS = %w[query variables extensions operationName].freeze

      def graphql_request?(env)
        env["REQUEST_METHOD"] == "POST" && graphql_path?(env["PATH_INFO"])
      rescue => e
        log_error("graphql_request? failed: #{e.class}")
        false
      end

      # Maximum response body size to read for GraphQL error extraction (32KB)
      # GraphQL error responses are small JSON - if it's bigger, skip it
      MAX_GRAPHQL_RESPONSE_SIZE = 32 * 1024
      MAX_REQUEST_BODY_BYTES = 64 * 1024

      # PARANOID-SAFE GraphQL error extraction
      #
      # This method extracts GraphQL errors from the response body with
      # ABSOLUTE SAFETY guarantees. It will return nil on ANY doubt.
      #
      # SAFETY RULES (non-negotiable):
      # 1. NEVER call behavior-inducing methods on the body (.each, .read, .close, .to_a, etc.)
      # 2. NEVER reassign or replace the body
      # 3. ONLY use instance_variable_get to peek inside wrappers (read-only memory access)
      # 4. ONLY proceed if we find a plain Array of plain Strings
      # 5. ONLY proceed if total size is small
      # 6. On ANY exception, return nil immediately
      #
      # WHY SO PARANOID:
      # - This gem runs in production apps we don't control
      # - Response bodies can be: streaming, file-backed, lazy, proxied, etc.
      # - Calling methods on unknown body types can: hang, crash, corrupt, consume memory
      # - We'd rather miss some GraphQL errors than risk breaking ANY app
      #
      # WHAT WE DO:
      # - Use instance_variable_get (pure memory read, zero side effects) to peek inside wrappers
      # - Rack::BodyProxy stores the real body in @body instance variable
      # - ActionDispatch::Response::RackBody stores it in @response.@stream.@buf or similar
      # - We try to find the underlying Array without calling any methods
      #
      # @param body [Object] Rack response body - WE DO NOT TOUCH THIS (except instance_variable_get)
      # @return [String, nil] Error message or nil (nil = safe default)
      def safely_read_graphql_errors(body)
        # Try to extract the underlying array from the body
        # This uses ONLY instance_variable_get which is a pure memory read
        inner_array = extract_inner_array_safely(body)

        # If we couldn't find a plain Array, give up
        return nil unless inner_array

        # Now validate and read the array
        read_array_for_graphql_errors(inner_array)
      rescue
        # ANY exception = return nil, never crash, never log (logging might fail too)
        # We intentionally swallow everything here for maximum safety
        nil
      end

      # Extract the underlying Array from a response body using ONLY instance_variable_get
      #
      # instance_variable_get is a PURE MEMORY READ - it cannot:
      # - Trigger any callbacks or side effects
      # - Cause network IO
      # - Modify any state
      # - Raise exceptions (except if the object is frozen in weird ways)
      #
      # This makes it safe to peek inside wrapper objects.
      #
      # @param body [Object] Response body (might be Array, BodyProxy, or other wrapper)
      # @return [Array, nil] The underlying Array if found and safe, nil otherwise
      def extract_inner_array_safely(body)
        # CASE 1: Already a plain Array - perfect
        return body if body.class == Array

        # CASE 2: Rack::BodyProxy - wraps body in @body instance variable
        # This is the most common case in Rails
        if body.class.name == "Rack::BodyProxy"
          inner = body.instance_variable_get(:@body)
          return inner if inner.class == Array
          # If @body is also wrapped, don't go deeper - too risky
          return nil
        end

        # CASE 3: ActionDispatch::Response::RackBody
        # Structure: RackBody -> @response -> @stream -> @buf (Array)
        # This is complex, let's try one level only
        if body.class.name == "ActionDispatch::Response::RackBody"
          response = body.instance_variable_get(:@response)
          return nil unless response

          # Try to get the stream
          stream = response.instance_variable_get(:@stream)
          return nil unless stream

          # Try to get the buffer
          buf = stream.instance_variable_get(:@buf)
          return buf if buf.class == Array

          return nil
        end

        # CASE 4: Unknown wrapper type - don't risk it
        # We only handle known, well-understood wrapper types
        nil
      rescue
        # Any error during extraction = give up safely
        nil
      end

      # Read an Array for GraphQL errors with full validation
      #
      # PRECONDITION: inner_array.class == Array (verified by caller)
      #
      # @param inner_array [Array] The array to read (must be exactly Array class)
      # @return [String, nil] Error message or nil
      def read_array_for_graphql_errors(inner_array)
        # SAFETY CHECK 1: Must not be empty
        return nil if inner_array.empty?

        # SAFETY CHECK 2: Every element must be exactly String class
        # We check class == String, not is_a?(String), to reject subclasses
        # that might have overridden methods
        return nil unless inner_array.all? { |part| part.class == String }

        # SAFETY CHECK 3: Calculate total size
        # Array#sum with a block is safe - it just iterates our verified Array
        total_size = inner_array.sum { |part| part.bytesize }

        # SAFETY CHECK 4: Must be small (error responses are small)
        return nil if total_size > MAX_GRAPHQL_RESPONSE_SIZE

        # SAFE TO PROCEED: inner_array is a plain Array of plain Strings, small size
        # Array#join creates a NEW string, does not modify the array
        response_text = inner_array.join

        # Parse and extract errors
        parse_graphql_errors(response_text)
      rescue
        # Any error = return nil safely
        nil
      end

      # Parse GraphQL response JSON and extract error messages
      #
      # This only receives a String that we created via join, so it's safe.
      #
      # @param response_text [String] Response body text (our copy, not original)
      # @return [String, nil] Combined error message or nil if no errors
      def parse_graphql_errors(response_text)
        return nil if response_text.nil? || response_text.empty?

        parsed = JSON.parse(response_text)
        return nil unless parsed.class == Hash  # Exact class check

        errors = parsed["errors"]
        return nil unless errors.class == Array && !errors.empty?  # Exact class check

        # Extract message from each error object
        messages = errors.map { |err| err["message"] if err.class == Hash }.compact
        return nil if messages.empty?

        # Return single message or join multiple with semicolon
        messages.size == 1 ? messages.first : messages.join("; ")
      rescue JSON::ParserError
        # Not valid JSON, skip
        nil
      rescue
        # Any other error, skip silently
        nil
      end

      # Check if GraphQL operation should be excluded from capture
      # Supports exact match and prefix match (patterns ending with *)
      # @param operation_name [String, nil] GraphQL operation name
      # @return [Boolean]
      def excluded_graphql_operation?(operation_name)
        return false if operation_name.nil? || operation_name.empty?

        excluded = EzLogsAgent.configuration.all_excluded_graphql_operations
        excluded.any? { |pattern| graphql_operation_matches?(operation_name, pattern) }
      rescue => e
        log_error("excluded_graphql_operation? failed: #{e.class}")
        false # Defensive: don't exclude if check fails
      end

      # Check if operation name matches an exclusion pattern
      # @param name [String] Operation name
      # @param pattern [String] Exclusion pattern (exact or with * for prefix)
      # @return [Boolean]
      def graphql_operation_matches?(name, pattern)
        if pattern.end_with?("*")
          # Prefix match: "__*" matches "__schema", "__type", etc.
          name.start_with?(pattern.chomp("*"))
        else
          # Exact match
          name == pattern
        end
      end

      # Read request body from Rack env
      # @param env [Hash] Rack environment
      # @return [String, nil] Request body or nil
      def read_request_body(env)
        input = env["rack.input"]
        return nil unless input
        # A body past MAX_REQUEST_BODY_BYTES (an upload, a bulk import) is not read for its fields:
        # they are not business context worth its memory. Same limit as the Next.js agent.
        return nil if env["CONTENT_LENGTH"].to_i > MAX_REQUEST_BODY_BYTES

        # Read at most one byte past the limit (a chunked body has no length), then rewind for the app.
        body = input.read(MAX_REQUEST_BODY_BYTES + 1)
        input.rewind
        body && body.bytesize > MAX_REQUEST_BODY_BYTES ? nil : body
      rescue => e
        log_error("read_request_body failed: #{e.class}")
        nil
      end

      # Infer GraphQL operation type from query string
      # @param query [String, nil] GraphQL query string
      # @return [String, nil] "query", "mutation", or "subscription"
      def infer_operation_type(query)
        return nil if query.nil? || query.empty?

        # Simple pattern matching for operation type
        # Use \A anchor (start of string) not ^ (start of line) to avoid
        # matching field names like "subscription" in multiline queries
        case query.strip
        when /\A\s*mutation/i
          "mutation"
        when /\A\s*subscription/i
          "subscription"
        when /\A\s*query/i, /\A\s*\{/
          "query"
        else
          nil
        end
      rescue => e
        log_error("infer_operation_type failed: #{e.class}")
        nil
      end

      # Infer GraphQL operation type from operation name
      # Uses naming conventions: Get*, Fetch*, List*, Find* are queries
      # @param operation_name [String, nil] GraphQL operation name
      # @return [String, nil] "query", "mutation", or nil
      def infer_operation_type_from_name(operation_name)
        return nil if operation_name.nil? || operation_name.empty?

        # Query prefixes (read operations)
        query_prefixes = %w[Get Fetch List Find Load Search Query]

        # Check if operation name starts with a query prefix
        if query_prefixes.any? { |prefix| operation_name.start_with?(prefix) }
          return "query"
        end

        # Mutation prefixes (write operations)
        mutation_prefixes = %w[Create Update Delete Remove Add Set Upsert]

        if mutation_prefixes.any? { |prefix| operation_name.start_with?(prefix) }
          return "mutation"
        end

        # Can't determine from name alone
        nil
      rescue => e
        log_error("infer_operation_type_from_name failed: #{e.class}")
        nil
      end

      # Extract GraphQL operation name from query string
      # Parses the operation name from queries like:
      #   "query blueprints($ids: [ID!]) { ... }" → "blueprints"
      #   "mutation CreateUser($input: CreateUserInput!) { ... }" → "CreateUser"
      #   "query { users { id } }" → nil (anonymous query)
      #   "{ users { id } }" → nil (shorthand query)
      #
      # @param query [String, nil] GraphQL query string
      # @return [String, nil] Operation name or nil if not found/anonymous
      def extract_operation_name_from_query(query)
        return nil if query.nil? || query.empty?

        # Match: query/mutation/subscription followed by optional whitespace,
        # then an operation name (identifier), then either ( or { or whitespace
        # The operation name is a GraphQL identifier: [_A-Za-z][_0-9A-Za-z]*
        match = query.match(/\A\s*(?:query|mutation|subscription)\s+([_A-Za-z][_0-9A-Za-z]*)/i)
        return match[1] if match

        # No named operation found (anonymous query or shorthand syntax)
        nil
      rescue => e
        log_error("extract_operation_name_from_query failed: #{e.class}")
        nil
      end

      # Sanitization (sensitive-key filtering, nesting depth limit,
      # array-size truncation) lives in `EzLogsAgent::Sanitizer` so the
      # same rules apply to HTTP params, GraphQL variables, and
      # ActiveJob/Sidekiq arguments. These helpers are thin wrappers
      # around that shared module.
      def sanitize_graphql_variables(variables)
        return nil if variables.nil?
        return nil unless variables.is_a?(Hash)
        return nil if variables.empty?

        variables.each_with_object({}) do |(key, value), result|
          result[key] = EzLogsAgent::Sanitizer.mask_generated_tokens(EzLogsAgent::Sanitizer.sanitize_value(key, value), key)
        end
      rescue => e
        log_error("sanitize_graphql_variables failed: #{e.class}")
        nil
      end

      def sanitize_variable_value(key, value, depth = 0)
        EzLogsAgent::Sanitizer.sanitize_value(key, value, depth)
      end

      # Extract context hash including actor if available
      # @return [Hash, nil]
      def extract_context
        context = {}

        # Include actor if set (via actor_from_request hook or with_actor)
        actor = EzLogsAgent::Actor.current
        context[:actor] = actor if actor

        # Include legacy user_id if present in RequestStore
        # (for backward compatibility)
        if defined?(RequestStore) && RequestStore.store[:user_id]
          context[:user_id] = RequestStore.store[:user_id]
        end

        context.empty? ? nil : context
      rescue => e
        log_error("extract_context failed: #{e.class}")
        nil
      end

      # Extract actor using configured hook, then apply User-Agent based
      # `actor_kind` detection. The customer's hook resolves WHO the
      # actor is (id/label); the UA detector resolves WHAT KIND. If the
      # hook returns nothing but the UA identifies a known LLM client,
      # synthesize a minimal agent actor so the Pulse Agent view has
      # something to anchor on.
      # @param env [Hash] Rack environment
      # @return [void]
      def extract_and_set_actor(env, quiet: false, status: nil)
        hook = EzLogsAgent.configuration.actor_from_request
        controller = env["action_controller.instance"]

        hook_actor = nil
        if hook.respond_to?(:call)
          warden = env["warden"]
          hook_actor = if warden && controller
                         HookController.guard(controller, warden) { |seen| call_hook(hook, env, seen) }
                       else
                         call_hook(hook, env, controller)
                       end
          # A sign-out cleared the person: ask the hook once more about the user Warden signed out.
          signed_out = RequestStore.store[SIGNED_OUT_KEY]
          if hook_actor.nil? && signed_out && controller
            hook_actor = HookController.guard(controller, warden, signed_out: signed_out) { |seen| call_hook(hook, env, seen) }
          end
          # No one signed in, and the request is Devise's own account action by the account's holder: the
          # hook is asked about that account, as if it were signed in.
          if hook_actor.nil? && controller && (holder = self.class.account_holder(env, controller, status))
            hook_actor = HookController.guard(controller, warden, signed_out: holder) { |seen| call_hook(hook, env, seen) }
          end
        end

        ua_match = EzLogsAgent::UserAgentDetector.classify(env["HTTP_USER_AGENT"])

        final_actor = merge_actor_with_ua(hook_actor, ua_match)
        EzLogsAgent::Actor.current = final_actor if final_actor
      rescue => e
        log_error("extract_and_set_actor failed: #{e.class}") unless quiet
        # Continue without actor - better than crashing
      end

      # The app's hook, never able to change the app's request: a `throw :warden` from its
      # authentication code (Devise's timeoutable, a locked account) is caught here, in our
      # `ensure`, instead of replacing the app's response. Returns nil then.
      def call_hook(hook, env, controller)
        thrown = true
        result = catch(:warden) do
          value = hook.call(env, controller)
          thrown = false
          value
        end
        thrown ? nil : result
      end

      # Merge the hook's actor with a UA-detected agent classification.
      #
      # Rules (matches the Phase 8 Week 1 plan):
      # - Hook actor present, no UA match -> hook actor unchanged.
      # - Hook actor present, UA match    -> hook id/label preserved;
      #   kind defaults to UA's kind only when the hook didn't supply one.
      # - No hook actor, UA match         -> synthesize an agent actor.
      # - No hook actor, no UA match      -> nil (unknown provenance).
      def merge_actor_with_ua(hook_actor, ua_match)
        if hook_actor && hook_actor.respond_to?(:[])
          return hook_actor if ua_match.nil?

          existing_kind = hook_actor[:kind] || hook_actor["kind"]
          return hook_actor if existing_kind && !existing_kind.to_s.empty?

          merged = hook_actor.dup
          merged[:kind] = ua_match[:kind]
          merged
        elsif ua_match
          {
            id: ua_match[:suggested_id],
            label: ua_match[:label],
            kind: ua_match[:kind]
          }
        end
      end

      # Clear actor context after request completes
      # @return [void]
      def clear_actor
        RequestStore.store.delete(SIGNED_OUT_KEY) if defined?(RequestStore)
        RequestStore.store.delete(SIGNED_IN_KEY) if defined?(RequestStore)
        RequestStore.store.delete(SESSION_USER_KEY) if defined?(RequestStore)
        EzLogsAgent::Actor.clear
      rescue => e
        log_error("clear_actor failed: #{e.class}")
        # Ignore - cleanup failure is not critical
      end

      # Setup correlation context for this request: the calling service's
      # correlation_id when trusted (Correlation.for_request), else a new one
      # @return [void]
      def setup_correlation(env)
        EzLogsAgent::Correlation.current = EzLogsAgent::Correlation.for_request(env)
      rescue => e
        log_error("setup_correlation failed: #{e.class}")
        # Continue without correlation - better than crashing
      end

      # Clear correlation context after request completes
      # @return [void]
      def clear_correlation
        EzLogsAgent::Correlation.clear
      rescue => e
        log_error("clear_correlation failed: #{e.class}")
        # Ignore - cleanup failure is not critical
      end

      # Get current correlation ID from Correlation module
      # @return [String, nil]
      def current_correlation_id
        EzLogsAgent::Correlation.current
      rescue => e
        log_error("current_correlation_id failed: #{e.class}")
        nil
      end

      # Determine outcome and error_message based on status, exception, and GraphQL errors
      #
      # Outcome rules (from user's perspective):
      # - Exception raised = failure (system error)
      # - 4xx status = failure (user's intent was not fulfilled)
      # - 5xx status = failure (server error)
      # - GraphQL errors in response = failure (business-level error)
      # - 2xx/3xx status = success
      # - nil status = success (no response yet, optimistic)
      #
      # @param status [Integer, nil] HTTP status code
      # @param exception [Exception, nil] Exception if raised
      # @param graphql_response_errors [String, nil] GraphQL errors from response body
      # @return [Array<String, String|nil>] [outcome, error_message]
      def determine_outcome(status, exception, graphql_response_errors = nil)
        return ["failure", "sign-in required"] if exception == :sign_in_required

        # Exception raised = failure
        if exception
          return ["failure", "#{exception.class}: #{exception.message}"]
        end

        # No status and no exception: the request was stopped without an answer from the app (a throw
        # we don't know): never call that a success.
        return ["failure", "the request did not finish"] if status.nil?

        # 4xx/5xx = failure (user's intent was not fulfilled)
        if status && status >= 400
          return ["failure", "HTTP #{status}"]
        end

        # GraphQL errors in response body = failure
        # This catches authorization errors, validation errors, etc. that return HTTP 200
        if graphql_response_errors
          return ["failure", graphql_response_errors]
        end

        # 2xx, 3xx, nil = success
        ["success", nil]
      end

      # A create that renders its "new" view (an update its "edit" view) with 200
      # and wrote no row showed the form again: the save was refused (validation
      # errors). Rails
      # 7+ answers 422 there; older apps and `render :new` without a status
      # answer 200. Proof from the template actually rendered, never a guess.
      FORM_VIEW_FOR = { "create" => "new", "update" => "edit" }.freeze
      REFUSED_FORM = "Not saved: the form was shown again"
      WRITE_METHODS = %w[POST PUT PATCH].freeze

      # A save that succeeded without some fields the form sent (EzLogsAgent::IgnoredFields): names only.
      def ignored_fields(outcome)
        return nil unless outcome == "success" # a record's save compared it (IgnoredFields.compare)

        EzLogsAgent::IgnoredFields.ignored
      end

      def refused_form(env, status, outcome, error_message)
        return [outcome, error_message] unless outcome == "success" && status == 200
        # Without DB capture there is no proof that nothing was written.
        return [outcome, error_message] unless EzLogsAgent.configuration.capture_database
        return [outcome, error_message] unless WRITE_METHODS.include?(env["REQUEST_METHOD"])

        form_view = FORM_VIEW_FOR[extract_action(env).to_s]
        template = EzLogsAgent::RenderedTemplate.first
        return [outcome, error_message] unless form_view && template
        return [outcome, error_message] if EzLogsAgent::RenderedTemplate.wrote_rows? # "save and add another"
        return [outcome, error_message] unless File.basename(template.to_s).split(".").first == form_view

        ["failure", REFUSED_FORM]
      rescue => e
        log_error("refused_form failed: #{e.class}")
        [outcome, error_message]
      end

      # A save refused by validation (422, or the form shown again with 200) says the app's own messages
      # ("Last name can't be blank"), never "HTTP 422". Only for those: a validation that failed inside a
      # request that then succeeded, or failed for another reason, is no reason of its.
      RECORD_INVALID = "ActiveRecord::RecordInvalid"

      def with_validation_reason(status, outcome, error_message)
        return error_message unless outcome == "failure" &&
                                    (status == 422 || error_message == REFUSED_FORM || error_message.to_s.start_with?(RECORD_INVALID))

        reason = EzLogsAgent::RenderedTemplate.validation_reason
        return reason if reason
        # A raised RecordInvalid's message lists every message, the ones invalid! never sends too (a :base sentence,
        # a personal field's): only its class goes when none could be kept.
        error_message.to_s.start_with?(RECORD_INVALID) ? RECORD_INVALID : error_message
      rescue => e
        log_error("validation reason failed: #{e.class}")
        error_message
      end

      # A write that redirects, wrote no row and leaves an alert for the next page (`flash[:alert]` or
      # `flash[:error]`, the Rails and Devise convention for "that didn't work") was refused: a refund
      # not issued, a review rejected. Only a flash set by this request counts (one carried over from
      # the last request is being discarded); `flash.now` never survives a redirect. Read-only: the
      # flash is read, never changed. Its text is the reason.
      FAILURE_FLASH_KEYS = %w[alert error].freeze
      MAX_FLASH_REASON = 200
      WRITE_REQUEST_METHODS = %w[POST PUT PATCH DELETE].freeze

      def refused_redirect(env, status, outcome, error_message)
        return [outcome, error_message] unless outcome == "success" && status.to_i.between?(300, 399)
        return [outcome, error_message] unless EzLogsAgent.configuration.capture_database
        return [outcome, error_message] unless WRITE_REQUEST_METHODS.include?(env["REQUEST_METHOD"])
        return [outcome, error_message] if EzLogsAgent::RenderedTemplate.wrote_rows?

        flash = env["action_dispatch.request.flash_hash"]
        kept = flash.respond_to?(:to_session_value) && flash.to_session_value
        flashes = kept.is_a?(Hash) ? kept["flashes"] : nil
        return [outcome, error_message] unless flashes.is_a?(Hash)

        reason = FAILURE_FLASH_KEYS.lazy.map { |key| flashes[key] }.find { |text| text.is_a?(String) && !text.strip.empty? }
        return [outcome, error_message] unless reason

        ["failure", reason.strip[0, MAX_FLASH_REASON]]
      rescue => e
        log_error("refused_redirect failed: #{e.class}")
        [outcome, error_message]
      end

      # A write that wrote no row while the app's own validation failed (a record's errors, read by
      # RenderedTemplate.invalid!) was refused, whatever it answered: an Inertia or Turbo app redirects back to
      # the form (302/303), an API answers 200 with its errors. The app's messages are the reason. Proof from
      # the validation itself, never from the status; a request that saved anything is never refused here.
      def refused_invalid(env, status, outcome, error_message)
        return [outcome, error_message] unless outcome == "success" && status.to_i.between?(200, 399)
        return [outcome, error_message] unless EzLogsAgent.configuration.capture_database
        return [outcome, error_message] unless WRITE_METHODS.include?(env["REQUEST_METHOD"])
        return [outcome, error_message] if EzLogsAgent::RenderedTemplate.wrote_rows?

        reason = EzLogsAgent::RenderedTemplate.validation_reason
        reason ? ["failure", reason] : [outcome, error_message]
      rescue => e
        log_error("refused_invalid failed: #{e.class}")
        [outcome, error_message]
      end

      # A write whose save was refused by the app's validation, and whose request then crashed (the form shown
      # again raised, a NoMethodError on the re-render): the crash is the step's error, the refusal's messages are
      # sent beside it as `refused_reason` ("Name can't be blank"), so the reader learns both. Only with proof that
      # the refusal stands: nothing was written in the request. The same messages, and the same filter, as a refusal.
      def refused_before_crash(env, status, outcome)
        return nil unless outcome == "failure" && (status.nil? || status.to_i >= 500)
        return nil unless EzLogsAgent.configuration.capture_database
        return nil unless WRITE_METHODS.include?(env["REQUEST_METHOD"])
        return nil if EzLogsAgent::RenderedTemplate.wrote_rows?

        EzLogsAgent::RenderedTemplate.validation_reason
      rescue => e
        log_error("refused_before_crash failed: #{e.class}")
        nil
      end

      # Get current time in milliseconds
      # @return [Integer]
      def current_time_ms
        (Time.now.to_f * 1000).to_i
      end

      # Log error (defensive, never crashes)
      # @param message [String]
      # @return [void]
      def log_error(message)
        EzLogsAgent::Logger.error("[HttpRequest] #{message}")
      rescue
        # Logging must never crash middleware
      end
    end
  end
end
