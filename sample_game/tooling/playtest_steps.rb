# The sample game's playtest steps for the kit's playtest runner:
#
#   /usr/bin/ruby ../tooling/playtest.rb --game-root . --minutes 3 --runner local --serve
#
# Each play cycle drives every declared action kind once: an arrow key
# (axis2), a tilt through the accelerometer override (axis1), Space and a
# finger on the Use button in turn (button) and a finger tap on the floor
# (tap_target), so a 3-minute run gathers well over 30 samples of each. The
# steps also check the invite link and its QR code, a guest joining through
# that link, a host handoff (in a second room: the guest is promoted when its
# host leaves and continues the same world from the party copy), a former
# guest that comes back to its room after the host left and hosts the room's
# world, not a fresh one of its own (a third room), the device
# save round trip, and that the host keeps its room and its save after a
# dropped socket and after a reload.
class SampleGamePlaytestSteps < AmberGameKit::Tooling::PlaytestSteps
  LIST_OF_ARROWS = [%w[ArrowRight ArrowRight], %w[ArrowDown ArrowDown], %w[ArrowLeft ArrowLeft], %w[ArrowUp ArrowUp]].freeze
  # Open floor tiles (column, row) the finger taps, away from the inner wall.
  LIST_OF_FLOOR_TILES = [[2, 2], [9, 2], [9, 7], [2, 7], [6, 6], [4, 5], [8, 4]].freeze
  TILE = 16
  STANDING_GRAVITY = { gravity_x: 0.0, gravity_y: 9.8, gravity_z: 0.0 }.freeze

  def list_of_declared_action_kinds
    %w[axis2 axis1 button tap_target]
  end

  def start(phone)
    # The sensor override goes on before the page listens for motion.
    phone.tilt(**STANDING_GRAVITY)
    playtest.eventually("the host phone opens a room", timeout: 30) { phone.eval("sampleGame.isReady && sampleGame.role === 'host' && sampleGame.code.length === 4") }
    @room_code = phone.eval("sampleGame.code")
    phone.tap_element("#tilt-button")
    playtest.eventually("tilt steering starts from the sensor", timeout: 5) { phone.eval("sampleGame.tiltAnswer") == "tilt" }
    check_invite(phone)
    check_guest_joins_by_the_invite_link(phone)
  end

  # The handoff and the return each open their own room with two or three
  # more phones, so they run once the measured play and resumes are over.
  def after_measurement(_phone)
    check_host_handoff
    check_former_guest_returns_to_a_hostless_room
  end

  def play(phone, seconds)
    deadline = Time.now + seconds
    cycle = 0
    while Time.now < deadline
      drive_one_cycle(phone, cycle)
      cycle += 1
    end
    playtest.check("play ran #{cycle} input cycles in #{seconds} s", "each cycle drives axis2, axis1, button and tap_target once") { cycle >= seconds / 3 }
    playtest.check("the use button changed the world", "use_count #{phone.eval("sampleGame.useCount")}") { phone.eval("sampleGame.useCount").to_i >= cycle / 2 }
    round_trip = phone.eval("sampleGame.checkSaveRoundTrip()")
    playtest.check("the device save round trip keeps the world", round_trip["detail"]) { round_trip["ok"] }
    @use_count_before_resume = phone.eval("sampleGame.useCount")
    phone.eval("sampleGame.flushSave()")
  end

  def drop_link(phone)
    welcomes_before = phone.eval("sampleGame.welcomeCount")
    dropped = phone.drop_sockets
    playtest.eventually("the host reopens room #{@room_code} after the dropped link", timeout: 10) do
      phone.eval("sampleGame.isLinkOpen && sampleGame.welcomeCount > #{welcomes_before.to_i} && sampleGame.role === 'host' && sampleGame.code === #{@room_code.to_json}")
    end
    dropped
  end

  def after_reload(phone)
    playtest.eventually("after a reload the host continues its device save in room #{@room_code}", timeout: 15) do
      phone.eval("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'host' && sampleGame.code === #{@room_code.to_json} && sampleGame.useCount === #{@use_count_before_resume.to_i}")
    end
  end

  private

  def drive_one_cycle(phone, cycle)
    code, key_name = LIST_OF_ARROWS[cycle % LIST_OF_ARROWS.size]
    phone.hold_key(code, key_name, 0.25)
    tap_floor(phone, LIST_OF_FLOOR_TILES[cycle % LIST_OF_FLOOR_TILES.size])
    sleep 0.15
    if cycle.even?
      phone.press_key("Space", " ")
    else
      phone.tap_element("#use-button")
    end
    sleep 0.1
    phone.tilt(gravity_x: cycle.even? ? 4.0 : -4.0, gravity_y: 9.0, gravity_z: 0.0)
    sleep 0.25
    phone.tilt(**STANDING_GRAVITY)
    sleep 0.2
  end

  def tap_floor(phone, tile)
    column, row = tile
    point = phone.eval("sampleGame.worldToPage(#{column * TILE + TILE / 2}, #{row * TILE + TILE / 2})")
    phone.tap(point["x"], point["y"])
  end

  def check_invite(phone)
    phone.tap_element("#invite-button")
    playtest.eventually("the Invite panel opens with the room code", timeout: 5) do
      phone.eval("!document.getElementById('invite-panel').hidden && document.getElementById('invite-code').textContent === #{@room_code.to_json}")
    end
    expected_link = phone.eval("new URL('?join=' + #{@room_code.to_json}, document.baseURI).href")
    link = phone.eval("document.getElementById('invite-link').textContent")
    playtest.check("the invite link is #{expected_link}", "the panel shows #{link}") { link == expected_link && phone.eval("sampleGame.inviteUrl") == expected_link }
    qr = phone.eval(<<~JS)
      (() => {
        const canvas = document.getElementById("invite-qr");
        const pixels = canvas.getContext("2d").getImageData(0, 0, canvas.width, canvas.height).data;
        let dark = 0;
        for (let index = 0; index < pixels.length; index += 4) if (pixels[index] < 128) dark += 1;
        return { modules: sampleGame.inviteQrModules(), darkShare: dark / (pixels.length / 4) };
      })()
    JS
    playtest.check("the QR code of the invite link is painted", "#{qr["modules"]} modules, #{(qr["darkShare"] * 100).round(1)}% dark") do
      qr["modules"] >= 21 && qr["darkShare"] > 0.2 && qr["darkShare"] < 0.7
    end
    phone.tap_element("#invite-close")
    playtest.eventually("the Invite panel closes", timeout: 5) { phone.eval("document.getElementById('invite-panel').hidden") }
    @invite_link = link
  end

  def check_guest_joins_by_the_invite_link(phone)
    guest = playtest.open_phone("guest")
    guest.navigate(@invite_link)
    playtest.eventually("a guest joins room #{@room_code} through the invite link", timeout: 20) do
      guest.eval("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'guest' && sampleGame.code === #{@room_code.to_json}")
    end
    playtest.eventually("the host sees the guest's walker", timeout: 10) { phone.eval("sampleGame.walkerCount") == 2 }
    before = phone.eval("sampleGame.useCount")
    guest.tap_element("#use-button")
    playtest.eventually("the guest's Use reaches the host's world", timeout: 10) { phone.eval("sampleGame.useCount") == before + 1 }
    guest.close
  end

  # Design 5.4 handoff, in a room of its own so the measured host plays on:
  # a guest holding the party copy is promoted when its host leaves, adopts
  # the room's world id and history, and saves that world under its own save.
  def check_host_handoff
    game_url = @invite_link.sub(/\?join=.*\z/, "")
    leaving_host = playtest.open_phone("handoff-host")
    leaving_host.navigate(game_url)
    playtest.eventually("a second host opens its own room for the handoff", timeout: 30) do
      leaving_host.eval("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'host' && sampleGame.code.length === 4")
    end
    handoff_code = leaving_host.eval("sampleGame.code")
    world_identifier = leaving_host.eval("sampleGame.worldIdentifier")
    staying_guest = playtest.open_phone("handoff-guest")
    staying_guest.navigate("#{game_url}?join=#{handoff_code}")
    playtest.eventually("the handoff guest joins room #{handoff_code} and holds a party copy", timeout: 20) do
      staying_guest.eval("sampleGame.isLinkOpen && sampleGame.role === 'guest' && sampleGame.hasPartyCopy")
    end
    leaving_host.tap_element("#use-button")
    playtest.eventually("the handoff guest sees the host's Use", timeout: 10) { staying_guest.eval("sampleGame.useCount") == 1 }
    leaving_host.close
    playtest.eventually("the guest takes the host role when its host leaves, adopting world #{world_identifier}", timeout: 20) do
      staying_guest.eval("sampleGame.role === 'host' && sampleGame.adoption === 'from_party_copy' && sampleGame.worldIdentifier === #{world_identifier.to_json}")
    end
    playtest.check("the promoted host keeps the world it was shown", "use_count #{staying_guest.eval("sampleGame.useCount")}") do
      staying_guest.eval("sampleGame.useCount") == 1
    end
    promoted_save = staying_guest.eval("sampleGame.checkPromotedSave()")
    playtest.check("the promoted host saves the room's world with its own hosting stint", promoted_save["detail"]) { promoted_save["ok"] }
    staying_guest.close
  end

  # A guest seated under a host leaves, its host leaves, and the guest comes
  # back (same tab, so it still holds its seat token): the relay seats it as
  # host through its welcome, and the page adopts the room's world instead of
  # sending the fresh world it loaded as the room's snapshot.
  def check_former_guest_returns_to_a_hostless_room
    game_url = @invite_link.sub(/\?join=.*\z/, "")
    first_host = playtest.open_phone("return-host")
    first_host.navigate(game_url)
    playtest.eventually("a third host opens its own room for the return", timeout: 30) do
      first_host.eval("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'host' && sampleGame.code.length === 4")
    end
    return_code = first_host.eval("sampleGame.code")
    world_identifier = first_host.eval("sampleGame.worldIdentifier")
    join_url = "#{game_url}?join=#{return_code}"
    returning_guest = playtest.open_phone("return-guest")
    returning_guest.navigate(join_url)
    playtest.eventually("the returning guest joins room #{return_code} under its host", timeout: 20) do
      returning_guest.eval("sampleGame.isLinkOpen && sampleGame.role === 'guest' && sampleGame.code === #{return_code.to_json}")
    end
    first_host.tap_element("#use-button")
    playtest.eventually("the returning guest sees the host's Use", timeout: 10) { returning_guest.eval("sampleGame.useCount") == 1 }
    returning_guest.navigate("about:blank")
    first_host.close
    sleep 1
    returning_guest.navigate(join_url)
    playtest.eventually("the former guest is welcomed as host of room #{return_code} and adopts world #{world_identifier}", timeout: 20) do
      returning_guest.eval("sampleGame.isLinkOpen && sampleGame.role === 'host' && sampleGame.worldIdentifier === #{world_identifier.to_json} && sampleGame.adoption !== null && sampleGame.adoption !== 'refused'")
    end
    playtest.check("the returning host keeps the room's world, not a fresh one", "use_count #{returning_guest.eval("sampleGame.useCount")}") do
      returning_guest.eval("sampleGame.useCount") == 1
    end
    watcher = playtest.open_phone("return-watcher")
    watcher.navigate(join_url)
    playtest.eventually("a guest joining after the return sees the room's world", timeout: 20) do
      watcher.eval("sampleGame.isLinkOpen && sampleGame.role === 'guest' && sampleGame.useCount === 1")
    end
    watcher.close
    returning_guest.close
  end
end
