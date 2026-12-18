import { sha256 } from "./miCloudCrypto.js";
import type { MiSession } from "./miCloudClient.js";

const day = 86400000;
const events = ["manual", "scheduled", "probe", "expired", "verified", "failed", "paused", "qr"] as const;
type Event = typeof events[number];

// Only timestamps and allowlisted event codes may enter the local history.
export class MiRenewalPlan {
  private readonly key: string;
  enabled = false;
  next = 0;
  last = 0;
  failures = 0;
  history: Array<[number, Event]> = [];

  constructor(session: MiSession, now = Date.now()) {
    const identity = new TextEncoder().encode(session.region + ":" + session.userId);
    this.key = "mijia.renewal." + Array.from(sha256(identity), b => b.toString(16).padStart(2, "0")).join("");
    try {
      const data = JSON.parse(localStorage.getItem(this.key) ?? "{}");
      this.enabled = data.enabled === true;
      for (const field of ["next", "last", "failures"] as const) {
        if (Number.isSafeInteger(data[field]) && data[field] >= 0) this[field] = data[field];
      }
      if (Array.isArray(data.history)) {
        for (const row of data.history.slice(-200)) {
          if (Array.isArray(row) && Number.isSafeInteger(row[0]) && row[0] > now - 30 * day &&
              row[0] <= now && events.includes(row[1])) this.history.push([row[0], row[1]]);
        }
        if (this.history.length !== data.history.length) this.save();
      }
    } catch { /* Storage may be unavailable. */ }
  }

  setEnabled(enabled: boolean, now = Date.now()) {
    this.enabled = enabled;
    this.next = enabled ? (this.last || now) + 5 * day : 0;
    this.failures = 0;
    this.save();
  }

  record(event: Event, now = Date.now()) {
    this.history.push([now, event]);
    this.history = this.history.slice(-200);
    if (event === "verified" || event === "qr") {
      this.last = now;
      this.setEnabled(this.enabled, now);
    } else if (event === "paused") {
      this.next = 0;
      this.save();
    } else this.save();
  }

  retry(now = Date.now()) {
    this.next = now + ([15, 60, 360][this.failures++] ?? 1440) * 60000;
    this.save();
  }

  save() {
    const { enabled, next, last, failures, history } = this;
    try { localStorage.setItem(this.key, JSON.stringify({ enabled, next, last, failures, history })); }
    catch { /* Diagnostics must never interrupt authentication. */ }
  }
}
