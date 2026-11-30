# A tiny Chrome DevTools Protocol client over --remote-debugging-pipe.
# Stdlib only: Chrome reads NUL-terminated JSON on fd 3 and writes on fd 4.
require "json"
require "tmpdir"
require "base64"
require "fileutils"

class ChromePipe
  CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

  # Scripts every page opened after this runs before the page's own scripts
  # (Page.addScriptToEvaluateOnNewDocument): the playtest's turn mode forces
  # relay-only ICE with one.
  @list_of_init_scripts = []
  class << self
    attr_reader :list_of_init_scripts
  end

  attr_reader :session_id, :profile_dir, :console_lines, :older_scripts_served

  # init_scripts run before this screen's page scripts only, after the shared
  # ones. older_scripts ({ "main.js" => source, ... }, paths under web/js/)
  # replace the page's own web/js files as Chrome fetches them, so this one
  # screen runs an older page (the playtest's mixed-version modes).
  def initialize(width: 390, height: 844, scale: 3, mobile: true, label: "phone", init_scripts: [], older_scripts: nil)
    @older_scripts = older_scripts
    @label = label
    @profile_dir = Dir.mktmpdir("amber_game_kit-#{label}-")
    to_chrome_read, @to_chrome = IO.pipe
    @from_chrome, from_chrome_write = IO.pipe
    # AMBER_GAME_KIT_CHROME_TRUSTED_SPKI (a base64 SHA-256 of a test certificate's public
    # key) lets this Chrome trust that one self-signed certificate, for a local
    # run of the relay's TLS listener; no other certificate check changes.
    list_of_trust_flags = ENV["AMBER_GAME_KIT_CHROME_TRUSTED_SPKI"].to_s.empty? ? [] : ["--ignore-certificate-errors-spki-list=#{ENV["AMBER_GAME_KIT_CHROME_TRUSTED_SPKI"]}"]
    @pid = Process.spawn(
      CHROME, "--headless=new", "--remote-debugging-pipe", "--user-data-dir=#{@profile_dir}",
      "--no-first-run", "--no-default-browser-check", "--disable-gpu-sandbox", "--mute-audio",
      "--autoplay-policy=no-user-gesture-required", "--window-size=#{width},#{height}", *list_of_trust_flags,
      3 => to_chrome_read, 4 => from_chrome_write, :err => File::NULL, :out => File::NULL
    )
    to_chrome_read.close
    from_chrome_write.close
    @next_id = 0
    @buffer = +""
    @events = []
    @console_lines = []
    @older_scripts_served = []
    target = command("Target.createTarget", { url: "about:blank" })
    attached = command("Target.attachToTarget", { targetId: target["targetId"], flatten: true })
    @session_id = attached["sessionId"]
    page("Page.enable")
    page("Runtime.enable")
    (ChromePipe.list_of_init_scripts + init_scripts).each { |source| page("Page.addScriptToEvaluateOnNewDocument", { source: source }) }
    page("Fetch.enable", { patterns: [{ urlPattern: "*/js/*", requestStage: "Request" }] }) if @older_scripts
    page("Emulation.setDeviceMetricsOverride", { width: width, height: height, deviceScaleFactor: scale, mobile: mobile })
    page("Emulation.setTouchEmulationEnabled", { enabled: mobile, maxTouchPoints: 2 }) if mobile
  end

  def command(method, params = {}, session = nil)
    @next_id += 1
    id = @next_id
    message = { id: id, method: method, params: params }
    message[:sessionId] = session if session
    @to_chrome.write(JSON.generate(message) + "\0")
    @to_chrome.flush
    loop do
      reply = read_message
      if reply["id"] == id
        raise "#{@label} #{method}: #{reply["error"]["message"]}" if reply["error"]
        return reply["result"]
      end
      remember_event(reply)
    end
  end

  def page(method, params = {})
    command(method, params, @session_id)
  end

  def navigate(url)
    page("Page.navigate", { url: url })
    wait_for("document.readyState === 'complete'", timeout: 15)
  end

  def eval(expression, await: true)
    result = page("Runtime.evaluate", { expression: expression, awaitPromise: await, returnByValue: true })
    if (details = result["exceptionDetails"])
      raise "#{@label} eval failed: #{details.dig("exception", "description") || details["text"]}"
    end
    result.dig("result", "value")
  end

  def wait_for(expression, timeout: 10)
    deadline = Time.now + timeout
    loop do
      value = eval("Boolean(#{expression})") rescue false
      return true if value
      raise "#{@label}: timed out waiting for #{expression}" if Time.now > deadline
      sleep 0.1
    end
  end

  def key(code, key_name, type)
    params = { type: type, code: code, key: key_name, windowsVirtualKeyCode: VIRTUAL_KEYS.fetch(code, 0) }
    page("Input.dispatchKeyEvent", params)
  end

  def hold_key(code, key_name, seconds)
    key(code, key_name, "keyDown")
    sleep seconds
    key(code, key_name, "keyUp")
  end

  def press_key(code, key_name)
    key(code, key_name, "keyDown")
    sleep 0.05
    key(code, key_name, "keyUp")
  end

  def tap(x, y)
    page("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x: x, y: y }] })
    sleep 0.05
    page("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] })
  end

  def element_center(selector)
    eval("(() => { const r = document.querySelector(#{selector.to_json}).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()")
  end

  def tap_element(selector)
    center_x, center_y = element_center(selector)
    tap(center_x, center_y)
  end

  def type_text(text)
    page("Input.insertText", { text: text })
  end

  # Presses at one point, drags to another, holds there, then lifts.
  def touch_hold_drag(from_x, from_y, to_x, to_y, seconds)
    page("Input.dispatchTouchEvent", { type: "touchStart", touchPoints: [{ x: from_x, y: from_y }] })
    6.times do |step|
      sleep 0.03
      fraction = (step + 1) / 6.0
      page("Input.dispatchTouchEvent", { type: "touchMove", touchPoints: [{ x: from_x + (to_x - from_x) * fraction, y: from_y + (to_y - from_y) * fraction }] })
    end
    sleep seconds
    page("Input.dispatchTouchEvent", { type: "touchEnd", touchPoints: [] })
  end


  def screenshot(path)
    image_base64 = page("Page.captureScreenshot", { format: "png" })["data"]
    File.binwrite(path, Base64.decode64(image_base64))
    path
  end

  def close
    command("Browser.close") rescue nil
    Process.wait(@pid) rescue nil
    FileUtils.rm_rf(@profile_dir)
  end

  VIRTUAL_KEYS = { "ArrowRight" => 39, "ArrowLeft" => 37, "ArrowUp" => 38, "ArrowDown" => 40,
                   "KeyD" => 68, "KeyA" => 65, "KeyW" => 87, "KeyS" => 83, "Space" => 32 }.freeze

  private

  def read_message
    loop do
      if (index = @buffer.index("\0"))
        raw = @buffer.slice!(0, index + 1)
        return JSON.parse(raw.chomp("\0"))
      end
      chunk = @from_chrome.readpartial(1 << 16)
      @buffer << chunk
    end
  end

  # Answers a paused web/js request with the older page's file, without
  # waiting for Chrome's reply (it arrives later and is ignored), so this
  # works while another command is waiting for its own reply.
  def serve_older_script(params)
    path = params.dig("request", "url").to_s.sub(/[?#].*\z/, "")[%r{/js/(.+)\z}, 1]
    source = path && @older_scripts[path]
    @next_id += 1
    reply = if source
              @older_scripts_served << path
              { id: @next_id, sessionId: @session_id, method: "Fetch.fulfillRequest",
                params: { requestId: params["requestId"], responseCode: 200, body: Base64.strict_encode64(source),
                          responseHeaders: [{ name: "Content-Type", value: "text/javascript; charset=utf-8" }, { name: "Cache-Control", value: "no-store" }] } }
            else
              { id: @next_id, sessionId: @session_id, method: "Fetch.continueRequest", params: { requestId: params["requestId"] } }
            end
    @to_chrome.write(JSON.generate(reply) + 0.chr)
    @to_chrome.flush
  end

  def remember_event(message)
    if message["method"] == "Fetch.requestPaused" && @older_scripts
      serve_older_script(message["params"])
    elsif message["method"] == "Runtime.consoleAPICalled"
      text = (message.dig("params", "args") || []).map { |arg| arg["value"] || arg["description"] }.join(" ")
      @console_lines << "[#{@label}] #{text}"
    elsif message["method"] == "Runtime.exceptionThrown"
      @console_lines << "[#{@label}] EXCEPTION #{message.dig("params", "exceptionDetails", "exception", "description")}"
    end
  end
end
