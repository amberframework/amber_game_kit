# A tiny Chrome DevTools Protocol client over --remote-debugging-pipe.
# Stdlib only: Chrome reads NUL-terminated JSON on fd 3 and writes on fd 4.
require "json"
require "tmpdir"
require "base64"
require "fileutils"
require "open3"
require_relative "kit_tooling"

class ChromePipe
  # The longest a command waits for Chrome's reply. A hung renderer then fails
  # the caller in a minute instead of holding a CI job to its timeout.
  REPLY_DEADLINE_SECONDS = 60
  # How long close waits for Chrome to exit before stopping it outright.
  EXIT_GRACE_SECONDS = 5

  # The reference phone (design section 7): 390 x 844 CSS px at device scale 3,
  # touch on, CPU throttled 4x and the DevTools "Fast 4G" network.
  REFERENCE_PHONE = { width: 390, height: 844, scale: 3, mobile: true }.freeze
  REFERENCE_CPU_THROTTLE_RATE = 4
  # DevTools presets: Fast 4G is 9 Mbps down and 1.5 Mbps up at 90%, 165 ms latency.
  NETWORK_BY_NAME = {
    "fast_4g" => { offline: false, latency: 165, downloadThroughput: 9_000_000 / 8 * 0.9, uploadThroughput: 1_500_000 / 8 * 0.9 },
    "slow_4g" => { offline: false, latency: 562.5, downloadThroughput: 1_600_000 / 8 * 0.9, uploadThroughput: 750_000 / 8 * 0.9 },
    "none" => { offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1 },
    # No network at all: new connections fail until another preset is set.
    "offline" => { offline: true, latency: 0, downloadThroughput: 0, uploadThroughput: 0 },
  }.freeze

  # What a page target answers to, for this screen's first tab and for every
  # tab open_tab adds. The includer supplies page(method, params) and @label.
  module PageCommands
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
  end

  # Another window of the same Chrome: it shares the first tab's profile
  # (localStorage, IndexedDB, cookies), as a second window or a reopened tab
  # of one phone's browser does. It opens as a new window, not a background
  # tab, so both pages stay visible and keep drawing, as two windows side by
  # side do (headless Chrome hides a page once another tab opens in front).
  # Its exceptions land in the first tab's console_lines. Close it with
  # close; the Chrome stays open.
  class Tab
    include PageCommands

    attr_reader :session_id, :target_id

    def initialize(browser, label)
      @browser = browser
      @label = label
      @target_id = browser.command("Target.createTarget", { url: "about:blank", newWindow: true })["targetId"]
      @session_id = browser.command("Target.attachToTarget", { targetId: @target_id, flatten: true })["sessionId"]
      page("Page.enable")
      page("Runtime.enable")
    end

    def page(method, params = {})
      @browser.command(method, params, @session_id)
    end

    def close
      @browser.command("Target.closeTarget", { targetId: @target_id }) rescue nil
    end
  end

  include PageCommands
  # Keeps every WebSocket the page opens in window.__amberGameKitSockets, so
  # the harness can drop the relay link (drop_sockets).
  SOCKET_TRACKER_SCRIPT = <<~JS.freeze
    (() => {
      const Native = window.WebSocket;
      if (!Native || Native.amberGameKitTracked) return;
      const list = window.__amberGameKitSockets = [];
      function Tracked(...list_of_arguments) { const socket = new Native(...list_of_arguments); list.push(socket); return socket; }
      Tracked.prototype = Native.prototype;
      Object.assign(Tracked, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3, amberGameKitTracked: true });
      window.WebSocket = Tracked;
    })();
  JS

  # The Chrome binary: the pinned Chrome for Testing that
  # fetch_wasm_toolchain.rb --chrome unpacked. AMBER_GAME_KIT_CHROME may name
  # another copy only when its `--version` prints the locked version line.
  # Anything else raises AmberGameKit::Tooling::Refusal, so no playtest, soak
  # or merge gate measures with an unpinned browser.
  def self.chrome_binary(env: ENV, lock: AmberGameKit::Tooling.toolchain_lock, version_line_of: method(:version_line_of))
    pin = lock.fetch("chrome_for_testing")
    expected = "Google Chrome for Testing #{pin.fetch("version")}"
    override = env["AMBER_GAME_KIT_CHROME"].to_s
    unless override.empty?
      printed = version_line_of.call(override)
      unless printed == expected
        raise AmberGameKit::Tooling::Refusal, "AMBER_GAME_KIT_CHROME=#{override} prints #{printed.inspect}; toolchain.lock.json pins #{expected.inspect}"
      end
      warn("chrome_pipe: using AMBER_GAME_KIT_CHROME=#{override} (#{printed})")
      return override
    end
    pinned = File.join(AmberGameKit::Tooling.default_toolchain_dir(lock), pin.fetch("executable"))
    return pinned if File.file?(pinned)
    raise AmberGameKit::Tooling::Refusal, "the pinned #{expected} is not at #{pinned}; run /usr/bin/ruby tooling/fetch_wasm_toolchain.rb --chrome"
  end

  # The pinned chrome-headless-shell (Chrome for Testing's headless-only
  # build) that fetch_wasm_toolchain.rb --chrome-headless-shell unpacked and
  # sha256-checked. web_socket_transport_check.rb launches it. Before every
  # launch its unpacked tree is hashed again and held to the tree sha256
  # toolchain_receipt.json recorded at unpacking (and the receipt to the
  # lock's download sha256), so a tree changed after its first fetch is not
  # launched as the pinned build. A missing, unrecorded or changed tree
  # raises AmberGameKit::Tooling::Refusal.
  def self.chrome_headless_shell_binary(lock: AmberGameKit::Tooling.toolchain_lock)
    pin = lock.fetch("chrome_headless_shell")
    toolchain_dir = AmberGameKit::Tooling.default_toolchain_dir(lock)
    pinned = File.join(toolchain_dir, pin.fetch("executable"))
    fetch_hint = "run /usr/bin/ruby tooling/fetch_wasm_toolchain.rb --chrome-headless-shell"
    unless File.file?(pinned)
      raise AmberGameKit::Tooling::Refusal, "the pinned chrome-headless-shell #{pin.fetch("version")} is not at #{pinned}; #{fetch_hint}"
    end
    receipt_path = File.join(toolchain_dir, "toolchain_receipt.json")
    receipt = File.exist?(receipt_path) ? AmberGameKit::Tooling.read_json(receipt_path) : {}
    fetched_sha = receipt.dig("sha256_by_name", "chrome_headless_shell")
    unless fetched_sha == pin.fetch("sha256")
      raise AmberGameKit::Tooling::Refusal, "#{receipt_path} records chrome-headless-shell fetched with sha256 #{fetched_sha.inspect}, the lock pins #{pin.fetch("sha256")}; #{fetch_hint}"
    end
    recorded_tree_sha = receipt.dig("tree_sha256_by_name", "chrome_headless_shell")
    raise AmberGameKit::Tooling::Refusal, "#{receipt_path} has no tree sha256 for chrome-headless-shell; #{fetch_hint}" unless recorded_tree_sha
    tree = File.join(toolchain_dir, pin.fetch("install_as"))
    actual_tree_sha = AmberGameKit::Tooling.tree_sha256(tree)
    unless actual_tree_sha == recorded_tree_sha
      raise AmberGameKit::Tooling::Refusal, "#{tree} hashes to #{actual_tree_sha}, the receipt recorded #{recorded_tree_sha} at unpacking; delete it and #{fetch_hint}"
    end
    pinned
  end

  # The switches every harness Chrome starts with, after the binary.
  # --use-mock-keychain --password-store=basic keep Chrome off the macOS login
  # keychain: a runner user with no login session otherwise leaves headless
  # Chrome waiting on the keychain, and the DevTools pipe never answers
  # (issue #3). The harness never needs stored passwords.
  # AMBER_GAME_KIT_CHROME_TRUSTED_SPKI (a base64 SHA-256 of a test certificate's public
  # key) lets this Chrome trust that one self-signed certificate, for a local
  # run of the relay's TLS listener; no other certificate check changes.
  # AMBER_GAME_KIT_CHROME_FLAGS adds Chrome switches (space-separated) after
  # these, such as a compositing switch to compare on a runner (the render
  # experiment).
  def self.list_of_launch_arguments(profile_dir:, width:, height:, env: ENV)
    trusted_spki = env["AMBER_GAME_KIT_CHROME_TRUSTED_SPKI"].to_s
    list_of_trust_flags = trusted_spki.empty? ? [] : ["--ignore-certificate-errors-spki-list=#{trusted_spki}"]
    list_of_extra_flags = env["AMBER_GAME_KIT_CHROME_FLAGS"].to_s.split
    ["--headless=new", "--remote-debugging-pipe", "--user-data-dir=#{profile_dir}",
     "--no-first-run", "--no-default-browser-check", "--disable-gpu-sandbox", "--mute-audio",
     "--use-mock-keychain", "--password-store=basic",
     "--autoplay-policy=no-user-gesture-required", "--window-size=#{width},#{height}", *list_of_trust_flags, *list_of_extra_flags]
  end

  # The first line path prints for --version, or nil when it does not run.
  def self.version_line_of(path)
    output, status = Open3.capture2e(path, "--version")
    status.success? ? output.lines.first.to_s.strip : nil
  rescue SystemCallError
    nil
  end

  # Scripts every page opened after this runs before the page's own scripts
  # (Page.addScriptToEvaluateOnNewDocument): the playtest's turn mode forces
  # relay-only ICE with one.
  @list_of_init_scripts = []
  class << self
    attr_reader :list_of_init_scripts
  end

  attr_reader :session_id, :profile_dir, :console_lines, :older_scripts_served, :list_of_finished_loads

  # init_scripts run before this screen's page scripts only, after the shared
  # ones. older_scripts ({ "main.js" => source, ... }, paths under web/js/)
  # replace the page's own web/js files as Chrome fetches them, so this one
  # screen runs an older page (the playtest's mixed-version modes).
  # profile: :reference_phone applies the reference phone (size, touch, 4x CPU
  # throttle, Fast 4G), records the network log and tracks the page's sockets.
  # record_network: true keeps list_of_finished_loads for any screen.
  # binary: the Chrome to launch (default ChromePipe.chrome_binary, the pinned
  # Chrome for Testing); list_of_extra_launch_flags: switches after the kit's
  # own, for this one Chrome (a net log path, say).
  def initialize(width: 390, height: 844, scale: 3, mobile: true, label: "phone", init_scripts: [], older_scripts: nil,
                 profile: nil, record_network: false, binary: nil, list_of_extra_launch_flags: [])
    if profile == :reference_phone
      width, height, scale, mobile = REFERENCE_PHONE.values_at(:width, :height, :scale, :mobile)
      record_network = true
      init_scripts = [SOCKET_TRACKER_SCRIPT] + init_scripts
    elsif profile
      raise ArgumentError, "unknown Chrome profile #{profile.inspect}"
    end
    @list_of_finished_loads = []
    @network_wall_offset = nil
    @older_scripts = older_scripts
    @label = label
    @profile_dir = Dir.mktmpdir("amber_game_kit-#{label}-")
    to_chrome_read, @to_chrome = IO.pipe
    @from_chrome, from_chrome_write = IO.pipe
    @pid = Process.spawn(
      binary || ChromePipe.chrome_binary, *ChromePipe.list_of_launch_arguments(profile_dir: @profile_dir, width: width, height: height),
      *list_of_extra_launch_flags,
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
    page("Network.enable") if record_network
    if profile == :reference_phone
      throttle_cpu(REFERENCE_CPU_THROTTLE_RATE)
      emulate_network("fast_4g")
    end
  end

  def throttle_cpu(rate)
    page("Emulation.setCPUThrottlingRate", { rate: rate })
  end

  # name: fast_4g, slow_4g, none or offline.
  def emulate_network(name)
    page("Network.emulateNetworkConditions", NETWORK_BY_NAME.fetch(name))
  end

  # Tilts the phone: overrides the accelerometer, which Chrome reports as
  # DeviceMotionEvent.accelerationIncludingGravity (m/s^2 on each axis), so the
  # page's tilt input reads it as it would a real phone's. A "gravity"
  # override reaches no devicemotion listener (Chrome 158 sends one event with
  # null axes), so the kit overrides the accelerometer. Call it once (at rest)
  # before the page starts listening: a page that asks for motion while no
  # sensor is overridden finds none and never hears one (TiltDevice then falls
  # back to the stick).
  TILT_SENSOR_TYPE = "accelerometer".freeze

  def tilt(gravity_x:, gravity_y:, gravity_z: 9.8)
    unless @is_tilt_sensor_overridden
      page("Emulation.setSensorOverrideEnabled", { enabled: true, type: TILT_SENSOR_TYPE })
      @is_tilt_sensor_overridden = true
    end
    page("Emulation.setSensorOverrideReadings", { type: TILT_SENSOR_TYPE, reading: { xyz: { x: gravity_x, y: gravity_y, z: gravity_z } } })
  end

  # Bytes Chrome received over the network (encodedDataLength) for loads that
  # finished at or before wall_seconds (Unix seconds). Needs record_network.
  def transferred_bytes_before(wall_seconds)
    @list_of_finished_loads.select { |load| load[:wall_seconds].nil? || load[:wall_seconds] <= wall_seconds }.map { |load| load[:encoded_bytes] }.inject(0, :+)
  end

  def reload
    page("Page.reload", { ignoreCache: false })
    wait_for("document.readyState === 'complete'", timeout: 15)
  end

  # Closes every WebSocket the page opened (profile :reference_phone tracks
  # them) and answers how many it closed.
  def drop_sockets
    eval("(() => { const list = window.__amberGameKitSockets || []; let count = 0; for (const socket of list) { if (socket.readyState <= 1) { socket.close(4000, 'harness dropped the link'); count += 1; } } return count; })()")
  end

  def command(method, params = {}, session = nil)
    @next_id += 1
    id = @next_id
    message = { id: id, method: method, params: params }
    message[:sessionId] = session if session
    @to_chrome.write(JSON.generate(message) + "\0")
    @to_chrome.flush
    @reply_deadline = Time.now + REPLY_DEADLINE_SECONDS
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

  # Opens another tab in this Chrome (this screen's profile) and answers it.
  def open_tab(label: "#{@label}-tab")
    Tab.new(self, label)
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

  # Closes Chrome, and stops it outright when it does not exit within the grace.
  def close
    command("Browser.close") rescue nil
    (EXIT_GRACE_SECONDS * 10).times do
      break if (Process.wait(@pid, Process::WNOHANG) rescue true)
      sleep 0.1
    end
    Process.kill("KILL", @pid) rescue nil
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
      seconds_left = @reply_deadline ? @reply_deadline - Time.now : nil
      is_out_of_time = seconds_left && (seconds_left <= 0 || !IO.select([@from_chrome], nil, nil, seconds_left))
      raise "#{@label}: no reply from Chrome within #{REPLY_DEADLINE_SECONDS} s" if is_out_of_time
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

  # Network.requestWillBeSent carries wall time beside the monotonic
  # timestamp, which maps loadingFinished onto the wall clock.
  def remember_network_event(message)
    params = message["params"] || {}
    case message["method"]
    when "Network.requestWillBeSent"
      @network_wall_offset ||= params["wallTime"] - params["timestamp"] if params["wallTime"] && params["timestamp"]
    when "Network.loadingFinished"
      wall_seconds = @network_wall_offset && params["timestamp"] ? params["timestamp"] + @network_wall_offset : nil
      @list_of_finished_loads << { request_id: params["requestId"], encoded_bytes: params["encodedDataLength"].to_i, wall_seconds: wall_seconds }
    end
  end

  def remember_event(message)
    remember_network_event(message) if message["method"].to_s.start_with?("Network.")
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
