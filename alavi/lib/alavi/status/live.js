// @ts-check
// The meter page's script: starts and stops a watch, and shows what
// GET /watch/<id> answers each second. The server makes and escapes the
// markup; other messages are set as text.

/** @param {string} id */
const element = (id) => {
  const found = document.getElementById(id);
  if (!found) throw new Error(`no #${id} on the page`);
  return found;
};

const live = element("live");
const startButton = /** @type {HTMLButtonElement} */ (element("start"));
const stopButton = /** @type {HTMLButtonElement} */ (element("stop"));

const periodMs = 1000;
const patienceMs = 4000;

/** The watch shown, null when there is none. @type {string | null} */
let current = null;

/** @param {string} message */
const say = (message) => {
  live.textContent = message;
};

/** @param {string} path */
const post = (path) =>
  fetch(path, { method: "POST", headers: { "X-Alavi-Token": live.dataset.token ?? "" }, keepalive: true });

const idle = () => {
  current = null;
  startButton.disabled = false;
  stopButton.disabled = true;
};

/** @param {string} id */
const look = async (id) => {
  const answer = await fetch(`/watch/${id}`, { signal: AbortSignal.timeout(patienceMs) });
  if (answer.status === 200) return await answer.json();
  if (answer.status === 404) return { over: true, text: "This reading is over. Start reading again to go on." };
  return { over: false, text: await answer.text() };
};

/** @param {string} id */
const follow = async (id) => {
  while (current === id) {
    const seen = await look(id).catch(() => ({ over: false, text: "The collector is not answering." }));
    // Stopped, or another watch started, while this answer was on its way.
    if (current !== id) return;
    if (seen.html === undefined) say(seen.text);
    else live.innerHTML = seen.html;
    if (seen.over) return idle();
    await new Promise((resolve) => setTimeout(resolve, periodMs));
  }
};

const start = async () => {
  startButton.disabled = true;
  say("Waiting for the line: in use by the collector.");
  try {
    const answer = await post(live.dataset.watch ?? "");
    const text = await answer.text();
    if (!answer.ok) {
      say(text);
      return idle();
    }
    current = text;
  } catch {
    say("The collector is not answering.");
    return idle();
  }
  stopButton.disabled = false;
  await follow(current);
};

const halt = () => {
  const id = current;
  if (id === null) return;
  idle();
  say("Stopped.");
  // Should this not arrive, the watch ends by itself some seconds later.
  post(`/watch/${id}/stop`).catch(() => {});
};

startButton.addEventListener("click", start);
stopButton.addEventListener("click", halt);
addEventListener("pagehide", halt);
