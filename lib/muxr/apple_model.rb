require "digest"
require "fileutils"
require "open3"

module Muxr
  class AppleModel
    SOURCE = File.expand_path("apple_model.swift", __dir__).freeze
    BIN_DIR = File.join(Dir.home, ".muxr", "bin").freeze
    UNAVAILABLE_EXIT = 2
    RECHECK_AFTER = 600
    RUN_TIMEOUT = 60
    COMPILE_TIMEOUT = 300

    class Unavailable < StandardError; end

    def self.supported?(platform = RUBY_PLATFORM)
      platform.include?("darwin")
    end

    def initialize(bin_dir: BIN_DIR, source: SOURCE, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @bin_dir = bin_dir
      @source = source
      @clock = clock
      @disabled = !self.class.supported?
      @retry_at = nil
    end

    def available?
      return false if @disabled
      @retry_at.nil? || @clock.call >= @retry_at
    end

    def call(instructions, prompt, max_tokens)
      raise Unavailable, "apple model unavailable" unless available?
      out, err, status = run([binary, instructions, max_tokens.to_s], prompt, RUN_TIMEOUT)
      if status&.exitstatus == UNAVAILABLE_EXIT
        @retry_at = @clock.call + RECHECK_AFTER
        raise Unavailable, err.strip
      end
      raise "apple model: #{err.strip}" unless status&.success?
      @retry_at = nil
      out
    end

    private

    def binary
      @binary ||= compile
    end

    def compile
      digest = Digest::SHA1.file(@source).hexdigest[0, 12]
      path = File.join(@bin_dir, "muxr-apple-model-#{digest}")
      return path if File.executable?(path)
      FileUtils.mkdir_p(@bin_dir)
      tmp = "#{path}.#{Process.pid}.tmp"
      _, err, status = run(["xcrun", "swiftc", "-O", @source, "-o", tmp], "", COMPILE_TIMEOUT)
      unless status&.success?
        @disabled = true
        FileUtils.rm_f(tmp)
        raise "apple model: compile failed: #{err.lines.first.to_s.strip}"
      end
      File.rename(tmp, path)
      path
    rescue Errno::ENOENT => e
      @disabled = true
      raise "apple model: #{e.message}"
    end

    def run(argv, input, timeout)
      Open3.popen3(*argv) do |stdin, stdout, stderr, thread|
        begin
          stdin.write(input)
        rescue Errno::EPIPE
          nil
        end
        stdin.close
        out = Thread.new { stdout.read }
        err = Thread.new { stderr.read }
        unless thread.join(timeout)
          Process.kill("KILL", thread.pid) rescue nil
          thread.join
          raise "#{File.basename(argv.first)} timed out after #{timeout}s"
        end
        [out.value, err.value, thread.value]
      end
    end
  end
end
