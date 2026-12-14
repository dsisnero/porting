# frozen_string_literal: true

# Fixtures for the local GitHub webhook receiver.

require "json"
require "openssl"

require_relative "gh_webhook"

$failures = 0

def test(name)
  yield
  print "."
rescue StandardError => error
  puts "\nFAIL #{name}: #{error.message}"
  error.backtrace.first(4).each { |line| puts "  #{line}" }
  $failures += 1
end

def assert(condition, message = "assertion failed")
  raise message unless condition
end

def assert_equal(expected, actual, message = nil)
  return if expected == actual
  raise(message || "expected #{expected.inspect}, got #{actual.inspect}")
end

test("signatures are verified with a shared secret") do
  body = JSON.generate("action" => "completed")
  secret = "s3cret"
  signature = "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', secret, body)}"
  assert(GhWebhook.verify(nil, nil, body), "no secret means nothing to verify")
  assert(GhWebhook.verify(secret, signature, body), "valid signature must pass")
  assert(!GhWebhook.verify(secret, "sha256=#{'0' * 64}", body), "wrong digest must fail")
  assert(!GhWebhook.verify(secret, "sha256=abc", body), "short digest must fail")
  assert(!GhWebhook.verify(secret, "sha1=#{'0' * 40}", body), "wrong algorithm must fail")
  assert(!GhWebhook.verify(secret, nil, body), "missing signature must fail")
end

test("workflow, release and check-suite payloads are summarized") do
  workflow = GhWebhook.summarize("workflow_run", {
    "action" => "completed",
    "workflow_run" => {
      "name" => "Release",
      "status" => "completed",
      "conclusion" => "failure",
      "head_branch" => "v0.1.0",
      "head_sha" => "72248ceffff",
      "id" => 42,
      "html_url" => "https://github.com/dsisnero/porting/actions/runs/42"
    }
  })
  assert_equal("Release", workflow["workflow"])
  assert_equal("failure", workflow["conclusion"])
  assert_equal("v0.1.0", workflow["tag"])
  assert_equal("72248ce", workflow["sha"])
  assert_equal("https://github.com/dsisnero/porting/actions/runs/42", workflow["url"])

  release = GhWebhook.summarize("release", {
    "action" => "published",
    "release" => {
      "tag_name" => "v0.1.0",
      "prerelease" => false,
      "assets" => [{ "name" => "porting-linux-x86_64.tar.gz" }],
      "html_url" => "https://github.com/dsisnero/porting/releases/tag/v0.1.0"
    }
  })
  assert_equal("v0.1.0", release["tag"])
  assert_equal(["porting-linux-x86_64.tar.gz"], release["assets"])

  suite = GhWebhook.summarize("check_suite", {
    "action" => "completed",
    "check_suite" => { "conclusion" => "success", "head_branch" => "main", "app" => { "name" => "GitHub Actions" } }
  })
  assert_equal("GitHub Actions", suite["app"])
  assert_equal({ "event" => "ping", "action" => "unknown" },
               GhWebhook.summarize("ping", { "action" => "unknown" }))
end

test("only terminal events resume a session") do
  assert(GhWebhook.terminal?("event" => "workflow_run", "action" => "completed"))
  assert(!GhWebhook.terminal?("event" => "workflow_run", "action" => "requested"))
  assert(GhWebhook.terminal?("event" => "release", "action" => "published"))
  assert(!GhWebhook.terminal?("event" => "release", "action" => "edited"))
  assert(!GhWebhook.terminal?("event" => "push", "action" => "created"))
  prompt = GhWebhook.prompt_for("event" => "workflow_run", "conclusion" => "success")
  assert(prompt.include?("conclusion=success"), prompt)
  assert(prompt.include?("without polling"), prompt)
end

test("only selected workflows and refs wake a session") do
  run = { "event" => "workflow_run", "workflow" => "Release", "ref" => "v0.1.0" }
  checks = { "event" => "workflow_run", "workflow" => "CLI checks", "ref" => "main" }
  assert(GhWebhook.selected?(run, [], ""))
  assert(!GhWebhook.selected?(run, ["CLI checks"], ""))
  assert(GhWebhook.selected?(run, ["Release"], ""))
  assert(!GhWebhook.selected?(checks, ["Release"], ""))
  assert(!GhWebhook.selected?(checks, [], "v"))
  assert(GhWebhook.selected?(run, [], "v"))
  assert(GhWebhook.selected?({ "event" => "release", "ref" => "v0.1.0" }, ["Release"], "v"))
end

puts
puts "#{$failures.zero? ? 'OK' : "#{$failures} failure(s)"}"
exit($failures.zero? ? 0 : 1)
