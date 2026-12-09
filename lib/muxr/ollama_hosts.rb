require "json"
require "net/http"

module Muxr
  class OllamaHosts
    PORT = 11434
    LOCAL = "http://localhost:#{PORT}".freeze
    TAILNET_TAG = "tag:ollama"
    TAILSCALE = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    PROBE_TIMEOUT = 2
    RECHECK_AFTER = 300

    def self.normalize(host)
      return host if host.include?("://")
      host.match?(/:\d+\z/) ? "http://#{host}" : "http://#{host}:#{PORT}"
    end

    def initialize(env: ENV, tailnet: -> { self.class.tailnet_peers }, probe: ->(url) { self.class.answers?(url) },
                   clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @env = env
      @tailnet = tailnet
      @probe = probe
      @clock = clock
      @picked = nil
      @picked_at = nil
    end

    def candidates
      pinned = @env["OLLAMA_HOST"].to_s
      return [self.class.normalize(pinned)] unless pinned.empty?
      listed = @env["MUXR_OLLAMA_HOSTS"].to_s.split(/[\s,]+/).reject(&:empty?)
      remote = listed.empty? ? @tailnet.call : listed
      (remote.map { |host| self.class.normalize(host) } + [LOCAL]).uniq
    end

    def pick
      return @picked if @picked && @clock.call - @picked_at < RECHECK_AFTER
      found = candidates.find { |url| @probe.call(url) }
      warn("muxr: ollama at #{found || "none of #{candidates.join(", ")}"}") if found != @picked
      @picked = found
      @picked_at = @clock.call
      found
    end

    def forget!
      @picked = nil
    end

    def self.tailnet_peers
      cli = File.executable?(TAILSCALE) ? TAILSCALE : "tailscale"
      status = JSON.parse(IO.popen([cli, "status", "--json"], err: File::NULL, &:read))
      (status["Peer"] || {}).values
        .select { |peer| peer["Online"] && Array(peer["Tags"]).include?(TAILNET_TAG) }
        .map { |peer| peer["DNSName"].to_s.chomp(".") }
        .reject(&:empty?)
    rescue SystemCallError, JSON::ParserError
      []
    end

    def self.answers?(url)
      uri = URI.join(url, "/api/tags")
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                      open_timeout: PROBE_TIMEOUT, read_timeout: PROBE_TIMEOUT) do |http|
        http.get(uri.path).is_a?(Net::HTTPSuccess)
      end
    rescue StandardError
      false
    end
  end
end
