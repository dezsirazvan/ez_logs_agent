# frozen_string_literal: true

require "ipaddr"

module EzLogsAgent
  # Which hosts get the X-Correlation-ID header (OutgoingHttp): only the app's own services, never a third
  # party (Stripe, OpenAI, AWS), whose strict APIs may refuse or sign an unknown header. Same rule as
  # ezlogs-nextjs (src/http/own-hosts.ts):
  #   - the app's internal network: localhost, private and loopback addresses, a name without a dot
  #     (a Docker or Kubernetes service), *.internal, *.local, *.lan, *.svc, *.cluster.local;
  #   - the hosts this app answers on and their subdomains: seen on its incoming requests, and named by its
  #     settings (the routes' and the mailer's default_url_options host), so a worker (Sidekiq, a rake task)
  #     that never answers a request knows them too;
  #   - the hosts in `correlation_hosts` ("api.example.com", or "*.example.com" for every subdomain).
  # Anything else gets no header: the call is still recorded, it just isn't joined to another service.
  module OwnHosts
    INTERNAL_SUFFIXES = %w[.localhost .internal .local .lan .svc .cluster.local].freeze
    # Private, loopback, link-local and shared (CGNAT, Tailscale) ranges.
    PRIVATE = %w[0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 172.16.0.0/12 192.168.0.0/16 127.0.0.0/8 169.254.0.0/16
                 ::1/128 fc00::/7 fe80::/10]
              .map { |range| IPAddr.new(range) }.freeze
    # The app's own hosts, newest last; a few are enough (a request's Host is the client's to choose).
    SERVED_MAX = 20
    @served = []
    @lock = Mutex.new

    class << self
      def include?(host)
        host = normalize(host)
        return false if host.empty?

        internal?(host) || served?(host) || configured?(host)
      rescue StandardError
        false
      end

      # A host this app answered a request on.
      def note(host)
        host = normalize(host)
        return if host.empty? || internal?(host)

        @lock.synchronize do
          next if @served.last == host

          @served.delete(host)
          @served << host
          @served.shift while @served.size > SERVED_MAX
        end
      rescue StandardError
        nil
      end

      # The host a Rack request was made to (Rack reads Host and X-Forwarded-Host, without the port),
      # learned only when Rails' host authorization (config.hosts) admitted it: without it, Host is
      # whatever a client sends, and a request with `Host: api.stripe.com` would make the app's calls
      # to Stripe carry the header. The app's own settings name its hosts in any case (settings_hosts).
      def note_request(env)
        return unless host_authorization?

        note(Rack::Request.new(env).host)
      rescue StandardError
        nil
      end

      def host_authorization?
        defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application &&
          (config = ::Rails.application.config).respond_to?(:hosts) && Array(config.hosts).any?
      rescue StandardError
        false
      end

      def reset!
        @lock.synchronize { @served = [] }
        @settings_hosts = nil
      end

      private

      def normalize(host) = host.to_s.strip.downcase.delete_prefix("[").delete_suffix("]").delete_suffix(".")

      def internal?(host)
        return true if host == "localhost" || !host.include?(".") && !host.include?(":")
        return true if INTERNAL_SUFFIXES.any? { |suffix| host.end_with?(suffix) }

        address = IPAddr.new(host)
        address = address.native # ::ffff:10.0.0.1 is 10.0.0.1
        PRIVATE.any? { |range| range.family == address.family && range.include?(address) }
      rescue IPAddr::Error
        false
      end

      def served?(host)
        served = @lock.synchronize { @served.dup } + settings_hosts
        served.any? { |own| host == own || host.end_with?(".#{own}") }
      end

      # The hosts the app's own settings name: its routes' and its mailer's default_url_options.
      # Kept once the app has booted (routes set their default_url_options late in boot); read afresh before.
      def settings_hosts
        return @settings_hosts if @settings_hosts

        hosts = begin
          options = []
          if defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application
            options << ::Rails.application.routes.default_url_options
            mailer = ::Rails.application.config.respond_to?(:action_mailer) ? ::Rails.application.config.action_mailer : nil
            options << mailer.default_url_options if mailer.respond_to?(:default_url_options)
          end
          named = options.filter_map { |o| o.is_a?(Hash) ? (o[:host] || o["host"]) : nil }
          # config.hosts: the names the app answers on ("app.example.com", ".example.com" for its subdomains).
          if defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application
            config = ::Rails.application.config
            named += Array(config.respond_to?(:hosts) ? config.hosts : nil).grep(String).map { |h| h.delete_prefix(".") }
          end
          named.map { |h| normalize(h.to_s.sub(%r{\A\w+://}, "").split(%r{[/:]}).first) }
               .reject { |h| h.empty? || internal?(h) }
        end
        booted = defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application&.initialized?
        booted ? (@settings_hosts = hosts) : hosts
      rescue StandardError
        []
      end

      def configured?(host)
        Array(EzLogsAgent.configuration.correlation_hosts).any? do |pattern|
          pattern = normalize(pattern)
          if pattern.start_with?("*.")
            host.end_with?(pattern.delete_prefix("*"))
          else
            !pattern.empty? && host == pattern
          end
        end
      end
    end
  end
end
