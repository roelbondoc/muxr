require "test_helper"
require "muxr/ollama_hosts"

class TestOllamaHosts < Minitest::Test
  def hosts(env: {}, tailnet: [], up: nil, clock: [0])
    probed = []
    subject = Muxr::OllamaHosts.new(
      env: env,
      tailnet: -> { tailnet },
      probe: ->(url) { probed << url; up.nil? || up.include?(url) },
      clock: -> { clock[0] }
    )
    [subject, probed]
  end

  def test_ollama_host_pins_one_host_and_skips_discovery
    subject, = hosts(env: { "OLLAMA_HOST" => "box:9999" }, tailnet: ["studio.ts.net"])
    assert_equal ["http://box:9999"], subject.candidates
    assert_equal ["https://box"], hosts(env: { "OLLAMA_HOST" => "https://box" })[0].candidates
  end

  def test_listed_hosts_come_before_localhost_and_replace_the_tailnet
    subject, = hosts(env: { "MUXR_OLLAMA_HOSTS" => "studio, mini:8080" }, tailnet: ["peer.ts.net"])
    assert_equal ["http://studio:11434", "http://mini:8080", "http://localhost:11434"], subject.candidates
  end

  def test_tagged_tailnet_peers_are_tried_before_localhost
    subject, = hosts(tailnet: ["studio.ts.net"])
    assert_equal ["http://studio.ts.net:11434", "http://localhost:11434"], subject.candidates
  end

  def test_the_first_host_that_answers_wins_and_is_remembered
    subject, probed = hosts(tailnet: ["studio.ts.net"], up: ["http://localhost:11434"])
    _, err = capture_io do
      assert_equal "http://localhost:11434", subject.pick
      assert_equal "http://localhost:11434", subject.pick
    end
    assert_equal ["http://studio.ts.net:11434", "http://localhost:11434"], probed
    assert_match(/ollama at http:\/\/localhost/, err)
  end

  def test_a_remote_that_comes_up_is_picked_on_the_next_recheck
    clock = [0]
    up = ["http://localhost:11434"]
    subject, = hosts(tailnet: ["studio.ts.net"], up: up, clock: clock)
    capture_io { subject.pick }
    up << "http://studio.ts.net:11434"
    clock[0] = Muxr::OllamaHosts::RECHECK_AFTER
    capture_io { assert_equal "http://studio.ts.net:11434", subject.pick }
  end

  def test_forget_makes_the_next_pick_probe_again
    subject, probed = hosts
    capture_io { subject.pick }
    subject.forget!
    capture_io { subject.pick }
    assert_equal 2, probed.length
  end

  def test_nothing_answering_picks_nil
    subject, = hosts(up: [])
    capture_io { assert_nil subject.pick }
  end
end
