import { FountainPen } from "./fountain-pen.js";

const canvas = document.querySelector("canvas");
const context = canvas.getContext("2d");
const hint = document.getElementById("hint");
const clear = document.getElementById("clear");
// OpenPad's 100% page scale and the native base radius for its 0.8 mm nib.
const unitsPerPoint = 11 / 6;
const baseRadius = 2.079;
const paths = [];
let stroke = null;
let frame = 0;

function paint() {
  frame = 0;
  const scale = window.devicePixelRatio || 1;
  const width = Math.round(canvas.clientWidth * scale);
  const height = Math.round(canvas.clientHeight * scale);
  if (canvas.width !== width || canvas.height !== height) {
    canvas.width = width;
    canvas.height = height;
  }
  context.resetTransform();
  context.clearRect(0, 0, width, height);
  context.scale(scale / unitsPerPoint, scale / unitsPerPoint);
  context.fillStyle = getComputedStyle(canvas).color;
  for (const path of paths) context.fill(path);
  if (stroke) context.fill(stroke.pen.path(false, scale));
  hint.hidden = stroke !== null || paths.length > 0;
  clear.disabled = paths.length === 0;
}

function requestPaint() {
  if (!frame) frame = requestAnimationFrame(paint);
}

function sample(event, bounds) {
  // Browsers expose a normalized pen pressure. Pressureless pointers use travel alone.
  const force = event.pointerType === "pen" ? event.pressure * Math.fround(1.2) : null;
  stroke.pen.input(
    (event.clientX - bounds.left) * unitsPerPoint,
    (event.clientY - bounds.top) * unitsPerPoint,
    event.timeStamp / 1000,
    force,
  );
  if (force === null || force >= 1e-5) stroke.hasInk = true;
}

canvas.onpointerdown = event => {
  if (stroke || event.button !== 0) return;
  canvas.setPointerCapture(event.pointerId);
  stroke = {
    id: event.pointerId,
    pen: new FountainPen(baseRadius, event.pointerType === "pen", 1 / unitsPerPoint),
    hasInk: false,
  };
  sample(event, canvas.getBoundingClientRect());
  requestPaint();
};

canvas.onpointermove = event => {
  if (stroke?.id !== event.pointerId) return;
  const bounds = canvas.getBoundingClientRect();
  const samples = event.getCoalescedEvents?.();
  if (samples?.length) {
    for (const point of samples) sample(point, bounds);
  } else {
    sample(event, bounds);
  }
  requestPaint();
};

canvas.onpointerup = event => {
  if (stroke?.id !== event.pointerId) return;
  sample(event, canvas.getBoundingClientRect());
  if (stroke.hasInk) paths.push(stroke.pen.path(true, window.devicePixelRatio || 1));
  stroke = null;
  requestPaint();
};

canvas.onpointercancel = canvas.onlostpointercapture = event => {
  if (stroke?.id !== event.pointerId) return;
  stroke = null;
  requestPaint();
};

clear.onclick = () => {
  paths.length = 0;
  stroke = null;
  requestPaint();
};

new ResizeObserver(requestPaint).observe(canvas);
matchMedia("(prefers-color-scheme: dark)").addEventListener("change", requestPaint);
