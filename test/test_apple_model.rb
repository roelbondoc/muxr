require "test_helper"
require "tmpdir"
require "muxr/apple_model"

class TestAppleModel < Minitest::Test
  def with_helper(script)
    Dir.mktmpdir do |dir|
      source = File.join(dir, "apple_model.swift")
      File.write(source, "")
      model = Muxr::AppleModel.new(bin_dir: dir, source: source, clock: -> { @now })
      digest = Digest::SHA1.file(source).hexdigest[0, 12]
      helper = File.join(dir, "muxr-apple-model-#{digest}")
      File.write(helper, "#!/bin/sh\n#{script}\n")
      File.chmod(0o755, helper)
      @now = 0
      yield model
    end
  end

  def test_only_macos_is_supported
    assert Muxr::AppleModel.supported?("arm64-darwin25")
    refute Muxr::AppleModel.supported?("x86_64-linux")
  end

  def test_the_reply_comes_from_the_helper_with_the_prompt_on_stdin
    skip "needs macOS" unless Muxr::AppleModel.supported?
    with_helper('printf "%s|%s|" "$1" "$2"; cat') do |model|
      assert_equal "label it|32|screen", model.call("label it", "screen", 32)
    end
  end

  def test_a_model_that_is_not_ready_is_retried_later
    skip "needs macOS" unless Muxr::AppleModel.supported?
    with_helper('echo modelNotReady >&2; exit 2') do |model|
      assert_raises(Muxr::AppleModel::Unavailable) { model.call("", "x", 32) }
      refute model.available?
      @now = Muxr::AppleModel::RECHECK_AFTER
      assert model.available?
    end
  end

  def test_a_failed_generation_raises_without_backing_off
    skip "needs macOS" unless Muxr::AppleModel.supported?
    with_helper('echo guardrail >&2; exit 1') do |model|
      error = assert_raises(RuntimeError) { model.call("", "x", 32) }
      assert_match(/guardrail/, error.message)
      assert model.available?
    end
  end
end
