// The generic parts of Saga's web/js/renderer.js: the canvas sized to the
// screen (100dvh, safe-area insets), the following camera (on a map that fits
// the screen it behaves like Woodshop's and Quest's fixed camera), page <->
// world mapping through the same matrix as drawing, where a world point was
// drawn (for camera-projected checks), and whole-pixel sprite drawing.

// Styles a full-screen play field: the canvas fills the dynamic viewport
// height and keeps clear of the notch and home indicator.
export function fitCanvasToScreen(canvas) {
  Object.assign(canvas.style, {
    display: "block",
    width: "100vw",
    height: "100dvh",
    paddingTop: "env(safe-area-inset-top)",
    paddingRight: "env(safe-area-inset-right)",
    paddingBottom: "env(safe-area-inset-bottom)",
    paddingLeft: "env(safe-area-inset-left)",
    boxSizing: "border-box",
    touchAction: "none",
  });
}

// The safe-area insets in CSS px, read from a probe element.
export function safeAreaInsets(doc = document) {
  const probe = doc.createElement("div");
  probe.style.cssText = "position:fixed;visibility:hidden;padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left)";
  doc.body.appendChild(probe);
  const style = getComputedStyle(probe);
  const insets = { top: parseFloat(style.paddingTop) || 0, right: parseFloat(style.paddingRight) || 0, bottom: parseFloat(style.paddingBottom) || 0, left: parseFloat(style.paddingLeft) || 0 };
  probe.remove();
  return insets;
}

// Matches the canvas's backing store to its content box in device pixels.
export function resizeCanvasToBox(canvas) {
  const dpr = window.devicePixelRatio || 1;
  const box = canvas.getBoundingClientRect();
  const style = getComputedStyle(canvas);
  const width = box.width - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0);
  const height = box.height - (parseFloat(style.paddingTop) || 0) - (parseFloat(style.paddingBottom) || 0);
  canvas.width = Math.max(1, Math.round(width * dpr));
  canvas.height = Math.max(1, Math.round(height * dpr));
}

// A camera that follows a focus point over a map of columns x rows tiles of
// tileSize world pixels, scaled in whole pixels. viewTiles: how many tiles a
// portrait and a landscape screen show at most (Saga: 12x16 and 22x12).
export class FollowCamera {
  constructor(canvas, { tileSize, portraitTiles = [12, 16], landscapeTiles = [22, 12] }) {
    this.canvas = canvas;
    this.tileSize = tileSize;
    this.portraitTiles = portraitTiles;
    this.landscapeTiles = landscapeTiles;
    this.scale = 1;
    this.cameraX = 0;
    this.cameraY = 0;
  }

  fitScale(columns, rows) {
    const isPortrait = this.canvas.height >= this.canvas.width;
    const [maxColumns, maxRows] = isPortrait ? this.portraitTiles : this.landscapeTiles;
    const shownColumns = Math.min(columns, maxColumns);
    const shownRows = Math.min(rows, maxRows);
    const fit = Math.min(this.canvas.width / (shownColumns * this.tileSize), this.canvas.height / (shownRows * this.tileSize));
    return fit >= 2 ? Math.floor(fit) : fit;
  }

  // Centers on the focus, clamped to the map; a map smaller than the view sits in the middle.
  aim(columns, rows, focus) {
    this.scale = this.fitScale(columns, rows);
    const viewWidth = this.canvas.width / this.scale;
    const viewHeight = this.canvas.height / this.scale;
    const mapWidth = columns * this.tileSize;
    const mapHeight = rows * this.tileSize;
    const along = (center, view, size) => (size <= view ? (size - view) / 2 : Math.max(0, Math.min(size - view, center - view / 2)));
    this.cameraX = along(focus.x, viewWidth, mapWidth);
    this.cameraY = along(focus.y, viewHeight, mapHeight);
  }

  currentMatrix() {
    return new DOMMatrix([this.scale, 0, 0, this.scale, Math.round(-this.cameraX * this.scale), Math.round(-this.cameraY * this.scale)]);
  }

  // Sets the context's transform to the camera, for drawing the world.
  apply(ctx) { ctx.setTransform(this.currentMatrix()); }

  // Page (CSS pixel) coordinates -> world pixels, through the drawing matrix.
  pageToWorld(pageX, pageY) {
    const box = this.canvas.getBoundingClientRect();
    const style = getComputedStyle(this.canvas);
    const left = box.left + (parseFloat(style.paddingLeft) || 0);
    const top = box.top + (parseFloat(style.paddingTop) || 0);
    const contentWidth = box.width - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0);
    const dpr = this.canvas.width / contentWidth;
    const point = this.currentMatrix().inverse().transformPoint(new DOMPoint((pageX - left) * dpr, (pageY - top) * dpr));
    return { x: point.x, y: point.y };
  }

  // Where a world point lands on the page, read from the live canvas transform.
  recordDrawnPoint(ctx, worldX, worldY) {
    const devicePoint = ctx.getTransform().transformPoint(new DOMPoint(worldX, worldY));
    const box = this.canvas.getBoundingClientRect();
    const style = getComputedStyle(this.canvas);
    const left = box.left + (parseFloat(style.paddingLeft) || 0);
    const top = box.top + (parseFloat(style.paddingTop) || 0);
    const contentWidth = box.width - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0);
    const dpr = this.canvas.width / contentWidth;
    return { pageX: left + devicePoint.x / dpr, pageY: top + devicePoint.y / dpr };
  }
}

// Draws a sprite cell at a whole world pixel, smoothing off (pixel art),
// optionally mirrored left-right.
export function drawSprite(ctx, image, cell, worldX, worldY, { isMirrored = false } = {}) {
  ctx.imageSmoothingEnabled = false;
  const x = Math.round(worldX);
  const y = Math.round(worldY);
  if (!isMirrored) {
    ctx.drawImage(image, cell.x, cell.y, cell.width, cell.height, x, y, cell.width, cell.height);
    return;
  }
  ctx.save();
  ctx.translate(x + cell.width, y);
  ctx.scale(-1, 1);
  ctx.drawImage(image, cell.x, cell.y, cell.width, cell.height, 0, 0, cell.width, cell.height);
  ctx.restore();
}
