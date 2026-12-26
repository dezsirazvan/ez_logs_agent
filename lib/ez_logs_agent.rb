# frozen_string_literal: true

require_relative "ez_logs_agent/version"
require_relative "ez_logs_agent/configuration"
require_relative "ez_logs_agent/configuration_validator"
require_relative "ez_logs_agent/logger"
require_relative "ez_logs_agent/correlation"
require_relative "ez_logs_agent/rendered_template"
require_relative "ez_logs_agent/filtered_reads"
require_relative "ez_logs_agent/ignored_fields"
require_relative "ez_logs_agent/own_hosts"
require_relative "ez_logs_agent/outgoing_http"
require_relative "ez_logs_agent/outbound_capture"
require_relative "ez_logs_agent/actor_validator"
require_relative "ez_logs_agent/actor"
require_relative "ez_logs_agent/command"
require_relative "ez_logs_agent/user_agent_detector"
require_relative "ez_logs_agent/sensitive_patterns"
require_relative "ez_logs_agent/personal_fields"
require_relative "ez_logs_agent/encrypted_attributes"
require_relative "ez_logs_agent/bulk_sql_parser"
require_relative "ez_logs_agent/sanitizer"
require_relative "ez_logs_agent/graphql_root_field"
require_relative "ez_logs_agent/event_builder"
require_relative "ez_logs_agent/resource_extractor"
require_relative "ez_logs_agent/buffer"
require_relative "ez_logs_agent/app_version"
require_relative "ez_logs_agent/transport"
require_relative "ez_logs_agent/retry_sender"
require_relative "ez_logs_agent/flush_scheduler"
require_relative "ez_logs_agent/middleware/http_request"
require_relative "ez_logs_agent/capturers/job_capturer"
require_relative "ez_logs_agent/capturers/active_job_capturer"
require_relative "ez_logs_agent/transactional"
require_relative "ez_logs_agent/tenant"
require_relative "ez_logs_agent/capturers/database_capturer"
require_relative "ez_logs_agent/capturers/bulk_database_capturer"
require_relative "ez_logs_agent/capturers/action_cable_capturer"

# Load Railtie only when Rails is present
require_relative "ez_logs_agent/railtie" if defined?(Rails::Railtie)

module EzLogsAgent
  class Error < StandardError; end

  class << self
    # False once the Railtie found the configuration invalid (no project token, a bad server URL):
    # then the HTTP middleware only passes requests through, as jobs and database capture are
    # never installed. Nothing is captured, buffered or logged per request. True by default.
    attr_writer :active

    def active?
      @active != false
    end

    attr_writer :configuration

    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield(configuration)
    end

    def reset_configuration!
      @configuration = Configuration.new
    end
  end
end
