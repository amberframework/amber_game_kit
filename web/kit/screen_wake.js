// Keeps the phone's screen on during play (design 5, browser table row 12):
// request() runs inside the Join tap; the lock is asked for again whenever the
// page becomes visible, since the browser drops it when the page is hidden.
// When the request is refused (Low Power Mode, an older browser), onRefused()
// lets the page show a small "Screen may sleep; tap to keep playing" hint.

export class ScreenWake {
  constructor({ nav = navigator, doc = document, onRefused = () => {} } = {}) {
    this.nav = nav;
    this.doc = doc;
    this.onRefused = onRefused;
    this.sentinel = null;
    this.isWanted = false;
    doc.addEventListener("visibilitychange", () => {
      if (doc.visibilityState === "visible" && this.isWanted && !this.isHeld()) this.acquire();
    });
  }

  isHeld() { return Boolean(this.sentinel && !this.sentinel.released); }

  // Call from the Join tap. Answers true when the lock is held.
  request() {
    this.isWanted = true;
    return this.acquire();
  }

  async acquire() {
    if (!this.nav.wakeLock || typeof this.nav.wakeLock.request !== "function") {
      this.onRefused("unsupported");
      return false;
    }
    try {
      this.sentinel = await this.nav.wakeLock.request("screen");
      return true;
    } catch (error) {
      this.onRefused(error && error.name ? error.name : "refused");
      return false;
    }
  }

  async release() {
    this.isWanted = false;
    if (this.sentinel) {
      try { await this.sentinel.release(); } catch { /* already released */ }
      this.sentinel = null;
    }
  }
}
