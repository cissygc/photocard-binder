import "./style.css";
import { initAnalytics, track } from "./analytics.js";
import { accessToken, initAuth, signIn, signOut } from "./auth.js";

const $ = (selector) => document.querySelector(selector);
const STATUS_LABELS = { have: "I have it", wanted: "Wishlist", trade: "For trade" };

let config;
let cards = [];
let filter = "all";

const say = (text) => ($("#message").textContent = text);

async function api(path, options = {}) {
  const response = await fetch(`${config.apiUrl}${path}`, {
    ...options,
    headers: { Authorization: `Bearer ${await accessToken()}`, "Content-Type": "application/json" },
  });
  const body = response.status === 204 ? null : await response.json().catch(() => null);
  if (!response.ok) throw new Error(body?.error ?? `Request failed (${response.status})`);
  return body;
}

function element(tag, props = {}, ...children) {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children);
  return node;
}

function cardNode(card) {
  const photo = element("div", { className: "photo" });
  if (card.thumbnailUrl) {
    photo.append(element("img", { src: card.thumbnailUrl, alt: `${card.group} ${card.member}`, loading: "lazy" }));
  } else {
    photo.textContent = card.state === "failed" ? "⚠️ Failed" : "⏳ Processing";
  }

  const status = element("select");
  for (const [value, label] of Object.entries(STATUS_LABELS)) {
    status.append(element("option", { value, textContent: label, selected: value === card.status }));
  }
  status.onchange = () =>
    run(async () => {
      await api(`/cards/${card.id}`, { method: "PATCH", body: JSON.stringify({ status: status.value }) });
      card.status = status.value;
      track("change_card_status", { card_status: card.status });
      render();
    });

  const remove = element("button", { textContent: "Delete" });
  remove.onclick = () =>
    run(async () => {
      await api(`/cards/${card.id}`, { method: "DELETE" });
      cards = cards.filter((c) => c.id !== card.id);
      render();
    });

  return element(
    "article",
    { className: "card" },
    photo,
    element("strong", { textContent: card.member }),
    element("small", { textContent: [card.group, card.album].filter(Boolean).join(" · ") }),
    status,
    remove,
  );
}

function render() {
  const query = $("#search").value.trim().toLowerCase();
  const visible = cards.filter(
    (c) =>
      (filter === "all" || c.status === filter) && `${c.group} ${c.member}`.toLowerCase().includes(query),
  );
  $("#cards").replaceChildren(...visible.map(cardNode));
  updateCounts();
}

// Show how many cards each filter contains, e.g. "Have (3)".
function updateCounts() {
  document.querySelectorAll("#filters button").forEach((button) => {
    const key = button.dataset.filter;
    const count = key === "all" ? cards.length : cards.filter((c) => c.status === key).length;
    button.dataset.label ??= button.textContent;
    button.textContent = `${button.dataset.label} (${count})`;
  });
}

async function load() {
  cards = await api("/cards");
  render();
}

// Poll until the Lambda function has produced the thumbnail.
async function waitForThumbnail(id) {
  for (let attempt = 0; attempt < 30; attempt++) {
    await new Promise((resolve) => setTimeout(resolve, 2000));
    await load();
    const state = cards.find((c) => c.id === id)?.state;
    if (state !== "processing") return state;
  }
  return "processing";
}

async function addCard(form) {
  const data = new FormData(form);
  const file = data.get("photo");
  if (file.size > 5 * 1024 * 1024) throw new Error("The photo must be smaller than 5 MB.");

  say("Uploading…");
  const { id, upload } = await api("/cards", {
    method: "POST",
    body: JSON.stringify({
      group: data.get("group"),
      member: data.get("member"),
      album: data.get("album"),
      status: data.get("status"),
      contentType: file.type,
    }),
  });

  // Upload straight to S3 with the presigned POST.
  const s3Form = new FormData();
  for (const [key, value] of Object.entries(upload.fields)) s3Form.append(key, value);
  s3Form.append("file", file);
  const response = await fetch(upload.url, { method: "POST", body: s3Form });
  if (!response.ok) {
    await api(`/cards/${id}`, { method: "DELETE" });
    throw new Error("Upload failed.");
  }

  track("upload_photocard", { card_status: data.get("status") });
  form.reset();
  say("Creating the thumbnail…");
  await load();
  const state = await waitForThumbnail(id);
  say(state === "ready" ? "Card added 💜" : "The card was saved, but the thumbnail is not ready.");
}

async function run(task) {
  try {
    await task();
  } catch (error) {
    say(error.message);
  }
}

run(async () => {
  config = await (await fetch("/config.json", { cache: "no-store" })).json();
  initAnalytics(config.gaMeasurementId);
  const account = await initAuth(config);

  $("#sign-in").onclick = signIn;
  $("#sign-out").onclick = signOut;
  $("#sign-in").hidden = Boolean(account);
  $("#sign-out").hidden = !account;
  if (!account) return say("Sign in to open your binder.");

  $("#who").textContent = account.name ?? account.username;
  $("#app").hidden = false;
  $("#add").onsubmit = (event) => {
    event.preventDefault();
    const button = event.target.querySelector("button");
    button.disabled = true;
    run(() => addCard(event.target)).finally(() => (button.disabled = false));
  };
  $("#search").oninput = render;
  $("#filters").onclick = (event) => {
    if (!event.target.dataset.filter) return;
    filter = event.target.dataset.filter;
    document.querySelectorAll("#filters button").forEach((b) => b.classList.toggle("active", b === event.target));
    render();
  };

  say("Loading your cards…");
  await load();
  say("");
});
