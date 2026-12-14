# frozen_string_literal: true

# Receive GitHub webhooks on localhost and turn them into CI events.
#
# GitHub cannot reach a laptop directly, so pair this server with the
# `gh webhook forward` extension. It opens a websocket to GitHub's webhook
# relay, creates a temporary webhook on the repository, and forwards each
# delivery to this process as a normal HTTP POST with the original headers
# (including `X-Hub-Signature-256`).
#
#   export WEBHOOK_SECRET="$(openssl rand -hex 32)"
#   ruby scripts/gh_webhook.rb --port 8787 --spool temp/webhooks &
#   gh extension install cli/gh-webhook
#   gh webhook forward --repo=dsisnero/porting \
#     --events=workflow_run,release --secret="$WEBHOOK_SECRET" \
#     --url=http://127.0.0.1:8787/github
#
# Without `--resume` the server only reports events. With `--resume` it runs
# `opencode --session <id> --prompt <summary>` for terminal workflow, release
# and check-suite events, which is what wakes an idle agent session instead of
# polling `gh run watch`.

require "fileutils"
require "json"
require "openssl"
require "optparse"
require "socket"
require "time"

module GhWebhook
  MAX_BODY = 5 * 1024 * 1024
  TERMINAL_ACTIONS = {
    "workflow_run" => ["completed"],
    "check_suite" => ["completed"],
    "release" => ["published", "released"]
  }.freeze

  module_function

  def verify(secret, signature, body)
    return true if secret.nil? || secret.empty?
    return false unless signature.is_a?(String) && signature.start_with?("sha256=")
    expected = OpenSSL::HMAC.hexdigest("SHA256", secret, body)
    secure_compare(expected, signature.delete_prefix("sha256="))
  rescue StandardError
    false
  end

  def secure_compare(left, right)
    return false unless left.bytesize == right.bytesize
    return OpenSSL.fixed_length_secure_compare(left, right) if OpenSSL.respond_to?(:fixed_length_secure_compare)
    result = 0
    left.bytes.each_with_index { |byte, index| result |= byte ^ right.getbyte(index) }
    result.zero?
  end

  def summarize(event, payload)
    case event
    when "workflow_run"
      run = payload["workflow_run"] || {}
      {
        "event" => event,
        "action" => payload["action"],
        "workflow" => run["name"],
        "status" => run["status"],
        "conclusion" => run["conclusion"],
        "ref" => run["head_branch"],
        "tag" => (run["head_branch"].to_s.start_with?("v") ? run["head_branch"] : nil),
        "sha" => run["head_sha"].to_s[0, 7],
        "run" => run["id"],
        "url" => run["html_url"]
      }.compact
    when "release"
      release = payload["release"] || {}
      {
        "event" => event,
        "action" => payload["action"],
        "tag" => release["tag_name"],
        "prerelease" => release["prerelease"],
        "assets" => Array(release["assets"]).map { |asset| asset["name"] },
        "url" => release["html_url"]
      }.compact
    when "check_suite"
      suite = payload["check_suite"] || {}
      {
        "event" => event,
        "action" => payload["action"],
        "app" => suite.dig("app", "name"),
        "conclusion" => suite["conclusion"],
        "ref" => suite["head_branch"],
        "url" => suite["url"]
      }.compact
    else
      { "event" => event, "action" => payload["action"] }
    end
  end

  def terminal?(summary)
    TERMINAL_ACTIONS.fetch(summary["event"], []).include?(summary["action"])
  end

  # Only wake the session for the workflows and refs that matter; every other
  # delivery is still reported and spooled.
  def selected?(summary, workflows, ref_prefix)
    return false if summary["event"] == "workflow_run" && !workflows.empty? &&
      !workflows.include?(summary["workflow"].to_s)
    return false if !ref_prefix.empty? && !summary["ref"].to_s.start_with?(ref_prefix)
    true
  end

  def prompt_for(summary)
    details = summary.map { |key, value| "#{key}=#{value}" }.join(" ")
    "GitHub webhook: #{details}. Continue from this event without polling."
  end

  def read_request(connection)
    request = connection.gets.to_s
    return nil if request.empty?
    method, path, = request.split(" ")
    headers = {}
    while (line = connection.gets)
      break if line == "\r\n" || line == "\n"
      name, value = line.split(":", 2)
      headers[name.to_s.strip.downcase] = value.to_s.strip if name && value
    end
    length = headers["content-length"].to_i
    return method, path, headers, "" if length <= 0
    raise ArgumentError, "body exceeds #{MAX_BODY} bytes" if length > MAX_BODY
    [method, path, headers, connection.read(length)]
  end

  def respond(connection, status, body)
    connection.write("HTTP/1.1 #{status} #{status == 200 ? 'OK' : 'Rejected'}\r\n")
    connection.write("content-type: application/json\r\n")
    connection.write("content-length: #{body.bytesize}\r\n")
    connection.write("connection: close\r\n\r\n")
    connection.write(body)
  ensure
    connection.close
  end

  def resume(session, prompt, command, out)
    if session.to_s.empty?
      out.puts "webhook: no --session given; event reported only"
      return
    end
    argv = [command, "--session", session, "--prompt", prompt]
    out.puts "webhook: resuming #{session}"
    pid = Process.spawn(*argv, out: File::NULL, err: File::NULL)
    Process.detach(pid)
  end

  def serve(host:, port:, path:, secret:, spool:, session:, resume_command:, out:, workflows: [], ref_prefix: "")
    out.sync = true if out.respond_to?(:sync=)
    server = TCPServer.new(host, port)
    out.puts "webhook: listening on http://#{host}:#{port}#{path}"
    seen = {}
    loop do
      connection = server.accept
      Thread.new(connection) do |client|
        begin
          method, target, headers, body = read_request(client)
          next respond(client, 400, JSON.generate("error" => "unreadable request")) if method.nil?
          next respond(client, 404, JSON.generate("error" => "not found")) unless target.to_s.split("?").first == path
          next respond(client, 405, JSON.generate("error" => "POST only")) unless method == "POST"
          unless verify(secret, headers["x-hub-signature-256"], body)
            next respond(client, 401, JSON.generate("error" => "bad signature"))
          end
          delivery = headers["x-github-delivery"].to_s
          if seen.key?(delivery)
            next respond(client, 200, JSON.generate("status" => "duplicate"))
          end
          seen[delivery] = true
          seen.shift if seen.size > 256
          payload = JSON.parse(body)
          summary = summarize(headers["x-github-event"].to_s, payload)
          summary["delivery"] = delivery
          summary["received"] = Time.now.utc.iso8601
          out.puts JSON.generate(summary)
          if spool
            FileUtils.mkdir_p(spool)
            File.write(File.join(spool, "#{delivery.empty? ? Time.now.to_i : delivery}.json"),
                       JSON.pretty_generate(summary.merge("payload" => payload)))
          end
          if session && terminal?(summary) && selected?(summary, workflows, ref_prefix)
            resume(session, prompt_for(summary), resume_command, out)
          end
          respond(client, 200, JSON.generate("status" => "ok"))
        rescue ArgumentError => error
          respond(client, 413, JSON.generate("error" => error.message)) rescue nil
        rescue StandardError => error
          out.puts "webhook: #{error.class}: #{error.message}"
          respond(client, 500, JSON.generate("error" => error.message)) rescue nil
        end
      end
    end
  ensure
    server&.close
  end
end

if $PROGRAM_NAME == __FILE__
  options = {
    host: "127.0.0.1",
    port: 8787,
    path: "/github",
    secret: ENV["WEBHOOK_SECRET"].to_s,
    session: nil,
    spool: nil,
    resume_command: "opencode",
    workflows: [],
    ref_prefix: ""
  }
  OptionParser.new do |parser|
    parser.banner = "usage: gh_webhook.rb [--port PORT] [--secret SECRET] [--spool DIR] [--resume [--session ID]]"
    parser.on("--host HOST") { |value| options[:host] = value }
    parser.on("--port PORT", Integer) { |value| options[:port] = value }
    parser.on("--path PATH") { |value| options[:path] = value }
    parser.on("--secret SECRET") { |value| options[:secret] = value }
    parser.on("--spool DIR") { |value| options[:spool] = value }
    parser.on("--session ID") { |value| options[:session] = value }
    parser.on("--workflow NAME", "only resume for this workflow (repeatable)") do |value|
      options[:workflows] << value
    end
    parser.on("--ref PREFIX", "only resume when the ref starts with PREFIX") do |value|
      options[:ref_prefix] = value
    end
    parser.on("--resume", "wake the session on terminal events") do
      options[:session] ||= ENV["OPENCODE_SESSION_ID"].to_s
    end
    parser.on("--resume-command CMD") { |value| options[:resume_command] = value }
  end.parse!
  begin
    GhWebhook.serve(out: $stdout, **options)
  rescue Interrupt
    exit 0
  rescue StandardError => error
    warn "webhook: #{error.message}"
    exit 1
  end
end
