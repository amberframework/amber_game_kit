# Runs the kit's page specs (web/spec/*_spec.js) in headless Chrome.
#
#   /usr/bin/ruby tooling/web_spec.rb              every spec
#   /usr/bin/ruby tooling/web_spec.rb tilt invite  only those
#   /usr/bin/ruby tooling/web_spec.rb --serve      serve the repo and print the URL to open in a browser
#
# Serves the repository over a local HTTP server on 127.0.0.1 (a secure
# context, so IndexedDB and SubtleCrypto work), opens web/spec/index.html
# through tooling/chrome_pipe.rb, prints every result and exits 1 on any
# failure. Ruby 2.6 standard library only.
require "webrick"
require "json"
require_relative "chrome_pipe"

class PageSpecRun
  ROOT = File.expand_path("..", __dir__)
  SPEC_DIR = File.join(ROOT, "web", "spec")
  TIMEOUT_SECONDS = 120

  def initialize(list_of_arguments)
    @is_serve_only = list_of_arguments.delete("--serve")
    @list_of_names = list_of_arguments.empty? ? all_spec_names : list_of_arguments
  end

  def all_spec_names
    Dir.glob(File.join(SPEC_DIR, "*_spec.js")).sort.map { |path| File.basename(path, "_spec.js") }
  end

  def perform
    missing = @list_of_names.reject { |name| File.exist?(File.join(SPEC_DIR, "#{name}_spec.js")) }
    abort "No such spec: #{missing.join(", ")}" unless missing.empty?
    server, port = start_server
    url = "http://127.0.0.1:#{port}/web/spec/index.html?specs=#{@list_of_names.join(",")}"
    if @is_serve_only
      puts "Open #{url} (Ctrl-C stops the server)"
      trap("INT") { server.shutdown }
      server.start
      return 0
    end
    Thread.new { server.start }
    run_in_chrome(url)
  ensure
    server.shutdown if server && !@is_serve_only
  end

  def start_server
    server = WEBrick::HTTPServer.new(
      BindAddress: "127.0.0.1", Port: 0, DocumentRoot: ROOT, DirectoryIndex: [],
      Logger: WEBrick::Log.new(File::NULL), AccessLog: [],
      MimeTypes: WEBrick::HTTPUtils::DefaultMimeTypes.merge("js" => "text/javascript", "mjs" => "text/javascript", "wasm" => "application/wasm")
    )
    [server, server.config[:Port]]
  end

  def run_in_chrome(url)
    chrome = ChromePipe.new(width: 800, height: 900, scale: 1, mobile: false, label: "specs")
    started_at = Time.now
    chrome.navigate(url)
    chrome.wait_for("window.specResults && window.specResults.isDone", timeout: TIMEOUT_SECONDS)
    results = chrome.eval("JSON.stringify(window.specResults)")
    report(JSON.parse(results), chrome.console_lines, Time.now - started_at)
  ensure
    chrome.close if chrome
  end

  def report(results, console_lines, seconds)
    list_of_results = results["listOfResults"]
    list_of_load_errors = results["listOfLoadErrors"]
    list_of_results.each do |result|
      line = "#{result["isPassed"] ? "pass" : "FAIL"}  #{result["name"]} (#{result["ms"]} ms)"
      line += "\n      #{result["error"]}" unless result["isPassed"]
      puts line
    end
    list_of_load_errors.each { |error| puts "LOAD ERROR  #{error}" }
    failed = list_of_results.count { |result| !result["isPassed"] }
    unless failed.zero? && list_of_load_errors.empty?
      exceptions = console_lines.grep(/EXCEPTION/)
      puts "", "Console exceptions:", *exceptions unless exceptions.empty?
    end
    puts "", "Specs: #{@list_of_names.join(", ")}"
    puts "#{list_of_results.size} tests, #{failed} failed, #{list_of_load_errors.size} load errors (#{format("%.1f", seconds)} s)"
    failed.zero? && list_of_load_errors.empty? && !list_of_results.empty? ? 0 : 1
  end
end

exit(PageSpecRun.new(ARGV.dup).perform) if $PROGRAM_NAME == __FILE__
