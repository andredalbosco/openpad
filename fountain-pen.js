// OpenPad's FountainPen in native pen units. Fill the returned path with the nonzero rule.
const sub = (a, b) => [a[0] - b[0], a[1] - b[1]];
const addScaled = (a, b, k) => [a[0] + b[0] * k, a[1] + b[1] * k];
const squared = p => p[0] * p[0] + p[1] * p[1];
const length = p => Math.sqrt(squared(p));
function unit(p) {
  const n = length(p);
  return n === 0 ? [0, 0] : [p[0] * (1 / n), p[1] * (1 / n)];
}
function blend(a, b, oldWeight) {
  const newWeight = 1 - oldWeight;
  return [a[0] * oldWeight + b[0] * newWeight, a[1] * oldWeight + b[1] * newWeight];
}

const tailWeights = [[-2, 3, 6, 14], [-2, 3, 6, 7, 7],
                     [-2, 3, 6, 7, 6, 1], [-2, 3, 6, 7, 6, 3, -2]];
const forceStop = Math.fround(1.2);
const widthSmoothing = Math.fround(0.3);
const motionDecay = 0.95 * Math.sqrt(Math.fround(0.177));

function movingAverage(period) {
  const values = [];
  let index = 0;
  return (value, weight = 1) => {
    values[index] = value;
    index = (index + 1) % period;
    return (1 - weight) * value + weight * values.reduce((a, b) => a + b, 0) / values.length;
  };
}
function speedMultiplier(travel) {
  if (travel < 3) return 1.2 + (1 - 1.2) * (travel / 3);
  if (travel <= 8) return 1;
  return 1 - 0.5 * Math.min(1, (travel - 8) / 12);
}
function crosses(a, b) {
  const u = sub(b.outer, b.inner);
  const v = sub(a.outer, a.inner);
  const denominator = v[1] * u[0] - v[0] * u[1];
  if (Math.abs(denominator) < 0.0001) return false;
  const d = sub(a.inner, b.inner);
  const t = (v[1] * d[0] - v[0] * d[1]) / denominator;
  const p = addScaled(b.inner, u, t);
  return squared(sub(p, b.inner)) <= squared(u) && squared(sub(p, b.outer)) <= squared(u)
      && squared(sub(p, a.inner)) <= squared(v) && squared(sub(p, a.outer)) <= squared(v);
}

// CGPath.addEllipse starts on the positive X axis and proceeds toward positive Y.
function addDisk(path, {point: [x, y], radius: r}) {
  const c = 0.5522847498 * r;
  path.moveTo(x + r, y);
  path.bezierCurveTo(x + r, y + c, x + c, y + r, x, y + r);
  path.bezierCurveTo(x - c, y + r, x - r, y + c, x - r, y);
  path.bezierCurveTo(x - r, y - c, x - c, y - r, x, y - r);
  path.bezierCurveTo(x + c, y - r, x + r, y - c, x + r, y);
  path.closePath();
}
function outline(vertices) {
  const path = new Path2D();
  const last = vertices.length - 1;
  if (last < 1) return path;
  const sections = vertices.map(({point, radius}, i) => {
    const before = vertices[Math.max(0, i - 1)].point;
    const after = vertices[Math.min(last, i + 1)].point;
    const dir = unit(sub(after, before));
    const normal = [dir[1], -dir[0]];
    return {dir, outer: addScaled(point, normal, radius), inner: addScaled(point, normal, -radius),
            outerTangent: [0, 0], innerTangent: [0, 0], round: false};
  });
  for (let i = 0; i < last; i++) {
    const a = sections[i], b = sections[i + 1];
    const turn = Math.atan2(b.dir[1] * a.dir[0] - b.dir[0] * a.dir[1],
                            b.dir[0] * a.dir[0] + b.dir[1] * a.dir[1]);
    if (Math.abs(turn) > 0.7853981633975 || crosses(b, a) || last === 1) {
      a.round = b.round = true;
    }
  }
  for (let i = 0; i <= last; i++) {
    const s = sections[i];
    if (s.round) {
      s.outerTangent = s.innerTangent = s.dir;
    } else if (i > 0) {
      const previous = sections[i - 1], next = sections[Math.min(last, i + 1)];
      s.outerTangent = unit(sub(next.outer, previous.outer));
      s.innerTangent = unit(sub(next.inner, previous.inner));
    }
  }

  path.moveTo(...sections[0].outer);
  for (let i = 0; i < last; i++) {
    const a = sections[i], b = sections[i + 1];
    const n = length(sub(b.outer, a.outer)) / 3;
    path.bezierCurveTo(...addScaled(a.outer, a.outerTangent, n),
                       ...addScaled(b.outer, b.outerTangent, -n), ...b.outer);
  }
  path.lineTo(...sections[last].inner);
  for (let i = last - 1; i >= 0; i--) {
    const a = sections[i], b = sections[i + 1];
    const n = length(sub(b.inner, a.inner)) / 3;
    path.bezierCurveTo(...addScaled(b.inner, b.innerTangent, -n),
                       ...addScaled(a.inner, a.innerTangent, n), ...a.inner);
  }
  path.lineTo(...sections[0].outer);
  for (let i = 1; i < last; i++) {
    if (sections[i].round && sections[i + 1].round) {
      addDisk(path, vertices[i + 1]);
      addDisk(path, vertices[i]);
    }
  }
  addDisk(path, vertices[last]);
  addDisk(path, vertices[0]);
  return path;
}

export class FountainPen {
  constructor(base = 2.079, pencil = true, zoom = 1) {
    this.base = base;
    this.zoom = zoom;
    this.motionWeight = pencil ? motionDecay * motionDecay : motionDecay;
    this.points = [];
    this.samples = [];
    this.pressures = new Map();
    this.recent = [];
    this.initial = this.smooth = this.lastTime = null;
    this.traveled = this.startupCount = this.nextID = 0;
    this.pastStartup = false;
  }

  // Force is in UIKit Pencil units; null represents a pressureless pointer.
  input(x, y, time, forceOrNull) {
    const id = this.nextID++;
    if (![x, y, time].every(Number.isFinite)) return id;
    if (forceOrNull != null) {
      if (!Number.isFinite(forceOrNull)) return id;
      this.pressures.set(id, forceOrNull);
      if (forceOrNull < 1e-5) return id;
    }
    const point = [x, y], last = this.points.at(-1);
    let travel = 1;
    if (last && time > this.lastTime) {
      travel = length(sub(last, point));
      if (!this.pastStartup) {
        this.traveled += travel;
        if (this.traveled * this.zoom > 2 * this.base) {
          this.pastStartup = true;
          this.startupCount = this.points.length;
        }
      }
    }
    this.lastTime = time;
    if (last && Math.abs(last[0] - x) < 0.5 / this.zoom && Math.abs(last[1] - y) < 0.5 / this.zoom) return id;
    let p = point;
    if (!this.pastStartup) {
      this.initial = blend(this.initial ?? p, p, 0.5);
      p = this.initial;
    }
    this.smooth = blend(this.smooth ?? p, p, this.motionWeight);
    const event = {id, travel};
    if (!last) {
      this.points.push(this.smooth);
      this.samples.push(event);
      this.recent = Array(6).fill(this.smooth);
    } else {
      this.points[this.points.length - 1] = this.smooth;
      this.samples[this.samples.length - 1] = event;
    }
    this.recent.push(this.smooth);
    if (this.recent.length > 7) this.recent.shift();
    for (let offset = 0; offset < tailWeights.length; offset++) {
      const index = this.points.length - 1 - offset;
      if (index <= 0) break;
      const weights = tailWeights[offset];
      const start = this.recent.length - weights.length;
      let xSum = 0, ySum = 0;
      for (let j = 0; j < weights.length; j++) {
        xSum += this.recent[start + j][0] * weights[j];
        ySum += this.recent[start + j][1] * weights[j];
      }
      this.points[index] = [xSum / 21, ySum / 21];
    }
    this.points.push(point);
    this.samples.push(event);
    return id;
  }

  correct(id, force) {
    if (this.pressures.has(id) && Number.isFinite(force)) this.pressures.set(id, force);
  }

  path(finishing = false, displayScale = 1) {
    const velocity = movingAverage(3), width = movingAverage(7);
    const radii = Array(this.points.length).fill(0);
    for (let i = 0; i < this.samples.length; i++) {
      const sample = this.samples[i], force = this.pressures.get(sample.id);
      const pressure = force === undefined ? 1 : 0.5 + (forceStop - 0.5) * Math.max(0, Math.min(1, force / forceStop));
      const travel = velocity(sample.travel) * this.zoom;
      const radius = width(pressure * speedMultiplier(travel) * this.base, i < this.startupCount ? 1 : widthSmoothing);
      radii[i] = Math.max(radii[i], radius);
      for (let j = i + 1; j < radii.length; j++) {
        const fraction = length(sub(this.points[j], this.points[i])) / (4 * radius);
        if (fraction >= 1) break;
        const t = 1 - fraction;
        const easing = t < 0.5 ? t * (t * (4 * t)) : 1 - 0.5 * (2 - 2 * t) ** 3;
        radii[j] = Math.max(radii[j], radius * easing);
      }
      for (let j = i - 1; j >= 0; j--) {
        const inside = radius * radius - squared(sub(this.points[j], this.points[i]));
        if (inside <= 0) break;
        radii[j] = Math.max(radii[j], Math.sqrt(inside));
      }
    }
    let trailing = 0;
    for (let i = this.samples.length - 1; i >= 4; i--) {
      if (!(this.pressures.get(this.samples[i].id) < 1e-5)) break;
      trailing++;
    }
    const count = this.points.length - Math.max(0, trailing - 1);
    const vertices = [];
    const threshold = 0.5 / this.zoom / displayScale;
    let distance = 0;
    for (let i = 0; i < count; i++) {
      if (finishing && count > 8 && i > 0 && i < count - 1) {
        distance += length(sub(this.points[i], this.points[i - 1]));
        if (distance <= threshold) continue;
        distance = 0;
      }
      vertices.push({point: this.points[i], radius: radii[i]});
    }
    return outline(vertices);
  }
}
