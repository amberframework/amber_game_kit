// Sound core lifted from Quest web/js/sound.js (the superset of the three
// games): one AudioContext for the page, created or resumed inside the Join
// tap; looping themes that crossfade through gain nodes (iPhones ignore an
// audio element's own volume); effects from decoded buffers with a
// synthesized blip when a file is missing; one spoken line at a time.
//
// On controller phones the page passes audioSessionType "ambient" (Safari's
// default, set to state the intent): the phone follows its silent switch and
// the player's own music keeps playing; the TV screen carries the sound.
// Game-specific cue lists (Quest's monster cries) stay in the game.

const FADE_SECONDS = 1.0;
const MUSIC_LEVEL = 0.34;

let sharedContext = null;

// The page's one AudioContext, made on first use (call inside a tap).
export function sharedAudioContext() {
  if (sharedContext) return sharedContext;
  const AudioContextClass = window.AudioContext || window.webkitAudioContext;
  if (!AudioContextClass) return null;
  sharedContext = new AudioContextClass();
  return sharedContext;
}

export class Sound {
  // game: names the music setting key (`<game>.music`); effectFileByName:
  // { cue: "file" } under audioPath; themeFileByName likewise for music;
  // audioSessionType: "ambient" on controller phones, null on the shared screen.
  constructor({ game, audioPath = "audio/", effectFileByName = {}, themeFileByName = {}, audioSessionType = "ambient",
    nav = navigator, doc = document, storage = globalThis.localStorage }) {
    this.game = game;
    this.audioPath = audioPath;
    this.effectFileByName = effectFileByName;
    this.themeFileByName = themeFileByName;
    this.audioSessionType = audioSessionType;
    this.nav = nav;
    this.storage = storage;
    this.context = null;
    this.buffers = new Map();
    this.tracks = new Map();
    this.theme = null;
    this.voice = null;
    this.isMusicOn = true;
    try { this.isMusicOn = storage.getItem(`${game}.music`) !== "off"; } catch { /* private mode */ }
    doc.addEventListener("visibilitychange", () => {
      if (doc.visibilityState === "visible" && this.context && this.context.state === "suspended") this.context.resume().catch(() => {});
    });
  }

  // Runs inside the Join tap (or any tap) so phones allow audio to start.
  unlock() {
    if (this.audioSessionType && this.nav.audioSession) {
      try { this.nav.audioSession.type = this.audioSessionType; } catch { /* older Safari */ }
    }
    if (this.context) {
      if (this.context.state === "suspended") this.context.resume().catch(() => {});
      return this.context;
    }
    this.context = sharedAudioContext();
    if (!this.context) return null;
    if (this.context.state === "suspended") this.context.resume().catch(() => {});
    this.master = this.context.createGain();
    this.master.gain.value = 0.9;
    this.master.connect(this.context.destination);
    for (const file of Object.values(this.effectFileByName)) {
      if (this.buffers.has(file)) continue;
      this.buffers.set(file, null);
      this.loadBuffer(`${this.audioPath}${file}.mp3`).then((buffer) => this.buffers.set(file, buffer)).catch(() => {});
    }
    this.applyMusic();
    return this.context;
  }

  loadBuffer(url) {
    const context = this.context;
    return fetch(url).then((response) => {
      if (!response.ok) throw new Error(url);
      return response.arrayBuffer();
    }).then((bytes) => new Promise((resolve, reject) => context.decodeAudioData(bytes, resolve, reject)));
  }

  track(theme) {
    const existing = this.tracks.get(theme);
    if (existing || !this.context || !this.themeFileByName[theme]) return existing;
    const element = new Audio(`${this.audioPath}${this.themeFileByName[theme]}.mp3`);
    element.loop = true;
    element.preload = "auto";
    const gain = this.context.createGain();
    gain.gain.value = 0;
    this.context.createMediaElementSource(element).connect(gain);
    gain.connect(this.master);
    const made = { element, gain };
    this.tracks.set(theme, made);
    return made;
  }

  toggleMusic() {
    this.isMusicOn = !this.isMusicOn;
    try { this.storage.setItem(`${this.game}.music`, this.isMusicOn ? "on" : "off"); } catch { /* private mode */ }
    this.applyMusic();
    return this.isMusicOn;
  }

  playTheme(name) {
    if (this.theme === name) return;
    this.theme = name;
    this.applyMusic();
  }

  applyMusic() {
    if (!this.context) return;
    const now = this.context.currentTime;
    const wanted = this.isMusicOn ? this.track(this.theme) : null;
    this.tracks.forEach((track) => {
      const target = track === wanted ? MUSIC_LEVEL : 0;
      track.gain.gain.cancelScheduledValues(now);
      track.gain.gain.setValueAtTime(track.gain.gain.value, now);
      track.gain.gain.linearRampToValueAtTime(target, now + FADE_SECONDS);
      if (target > 0 && track.element.paused) track.element.play().catch(() => {});
      if (target === 0 && !track.element.paused) {
        setTimeout(() => { if (track.gain.gain.value < 0.01) track.element.pause(); }, FADE_SECONDS * 1000 + 100);
      }
    });
  }

  // An effect cue; startAt (context seconds) schedules it, as Quest's cries do.
  play(name, { startAt = 0, level = 0.8 } = {}) {
    if (!this.context || !name) return;
    const buffer = this.buffers.get(this.effectFileByName[name]);
    if (!buffer) { this.blip(name); return; }
    const source = this.context.createBufferSource();
    const gain = this.context.createGain();
    gain.gain.value = level;
    source.buffer = buffer;
    source.connect(gain);
    gain.connect(this.master);
    source.start(startAt);
  }

  // A spoken line; a new line stops the last.
  speak(file) {
    if (!this.context || !file) return;
    this.hush();
    const token = {};
    this.voiceToken = token;
    this.loadBuffer(`${this.audioPath}${file}.mp3`).then((buffer) => {
      if (this.voiceToken !== token) return;
      const source = this.context.createBufferSource();
      const gain = this.context.createGain();
      gain.gain.value = 1.0;
      source.buffer = buffer;
      source.connect(gain);
      gain.connect(this.master);
      source.start();
      this.voice = source;
    }).catch(() => {});
  }

  hush() {
    this.voiceToken = null;
    if (this.voice) {
      try { this.voice.stop(); } catch { /* already ended */ }
      this.voice = null;
    }
  }

  blip(name) {
    const notes = { select: [880], miss: [300, 220], join: [659, 880], defeat: [392, 349, 330, 294] }[name] || [523, 659];
    const context = this.context;
    notes.forEach((frequency, index) => {
      const oscillator = context.createOscillator();
      const gain = context.createGain();
      const start = context.currentTime + index * 0.08;
      oscillator.type = "triangle";
      oscillator.frequency.value = frequency;
      gain.gain.setValueAtTime(0.0001, start);
      gain.gain.exponentialRampToValueAtTime(0.14, start + 0.01);
      gain.gain.exponentialRampToValueAtTime(0.0001, start + 0.16);
      oscillator.connect(gain);
      gain.connect(this.master);
      oscillator.start(start);
      oscillator.stop(start + 0.2);
    });
  }
}
