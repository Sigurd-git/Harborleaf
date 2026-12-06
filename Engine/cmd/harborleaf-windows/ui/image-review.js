"use strict";

let imageReview = null;

async function openImageReview(connection, op) {
  if (busy) return;
  const pending = [op.conflictOriginal, op.conflictCopy].filter(side => !side.complete);
  if (pending.length && !await confirm("fetchImages", "fetchImagesBody", "compareImages", {
    bodyArgs: [bytes(pending.reduce((sum, side) => sum + side.size, 0))]
  })) return;
  run("reviewImages", {id: connection.id, operationID: op.id}, review => {
    imageReview = {review, id: connection.id, operationID: op.id, ai: selectedAI(), task: null};
    $("image-model").textContent = imageReview.ai.label;
    $("image-file").textContent = op.conflictOriginal.path;
    $("image-mode").value = "side";
    $("image-zoom").value = "1";
    $("image-mode").options[1].disabled = !review.compared;
    $("image-mode").options[2].disabled = !review.differencePNG;
    $("image-advice").replaceChildren();
    $("image-ask").disabled = false;
    $("image-details").replaceChildren(imageMetadata("serverVersion", review.server), imageMetadata("localVersion", review.local));
    const facts = [];
    if (!review.compared) facts.push(t("compareUnavailable"));
    else if (review.changedPixels === 0) {
      facts.push(t(review.server.sha256 === review.local.sha256 ? "sameFileBytes" : "sameImagePixels"));
    } else {
      facts.push(t("changedPixels", review.changedPixels.toLocaleString(language), review.totalPixels.toLocaleString(language)));
      const box = review.changedBounds;
      if (box) facts.push(t("changedRegion", box.x, box.y, box.width, box.height));
    }
    facts.push(t("imageUnknown"));
    $("image-facts").textContent = facts.join(" ");
    for (const node of document.querySelectorAll("[data-image-choice]")) {
      node.disabled = connection.readOnly || (node.dataset.imageChoice === "keepLocal" && connection.status?.identityBlocked);
    }
    renderImagePanes();
    $("image-dialog").showModal();
  });
}

function imageMetadata(label, side) {
  const section = element("section");
  section.append(element("strong", "", t(label)),
    element("p", "", `${side.format.toUpperCase()} · ${side.width} × ${side.height} · ${t(side.hasTransparency ? "withAlpha" : "opaque")}`));
  const modified = side.modifiedAt > 0 ? new Date(side.modifiedAt * 1000).toISOString() : t("unknownTime");
  const list = element("dl");
  for (const [key, value] of [["fileModified", modified], ["captured", side.capturedAt], ["generated", side.generatedAt]]) {
    list.append(element("dt", "", t(key)), element("dd", "", value || t("unknownTime")));
  }
  section.append(list);
  return section;
}

function imagePane(label, pngs) {
  const pane = element("figure");
  const viewport = element("div", "image-viewport");
  viewport.tabIndex = 0;
  viewport.setAttribute("aria-label", t(label));
  const frame = element("div", "image-frame");
  for (const data of pngs) {
    const image = element("img");
    image.src = "data:image/png;base64," + data;
    image.alt = "";
    frame.append(image);
  }
  viewport.append(frame);
  pane.append(element("figcaption", "", t(label)), viewport);
  return pane;
}

function renderImagePanes() {
  if (!imageReview) return;
  const {server, local, differencePNG} = imageReview.review;
  const panes = $("image-panes");
  const mode = $("image-mode").value;
  panes.dataset.zoom = $("image-zoom").value;
  if (mode === "overlay") {
    panes.replaceChildren(imagePane("imageOverlay", [server.previewPNG, local.previewPNG]));
  } else if (mode === "difference") {
    panes.replaceChildren(imagePane("pixelDifference", [differencePNG]));
  } else {
    panes.replaceChildren(imagePane("serverVersion", [server.previewPNG]), imagePane("localVersion", [local.previewPNG]));
    const viewports = panes.querySelectorAll(".image-viewport");
    for (const [index, viewport] of viewports.entries()) {
      const other = viewports[1 - index];
      viewport.addEventListener("scroll", () => {
        if (Math.abs(other.scrollLeft - viewport.scrollLeft) > 1) other.scrollLeft = viewport.scrollLeft;
        if (other.scrollTop !== viewport.scrollTop) other.scrollTop = viewport.scrollTop;
      });
    }
  }
}

function imageRequest(session) {
  return {id: session.id, operationID: session.operationID,
          serverSHA256: session.review.server.sha256, localSHA256: session.review.local.sha256};
}

async function requestImageAdvice() {
  const session = imageReview;
  if (!session || session.task || !await confirm("aiConsent", "aiConsentBody", "sendPreviews", {titleArgs: [session.ai.label]})) return;
  if (imageReview !== session) return;
  session.task = new AbortController();
  $("image-ask").disabled = true;
  const output = $("image-advice");
  output.textContent = t("askingImageAI");
  try {
    const advice = await api("imageAdvice", {
      ...imageRequest(session), provider: session.ai.provider, model: session.ai.model, language,
      serverModifiedAt: session.review.server.modifiedAt, localModifiedAt: session.review.local.modifiedAt
    }, session.task.signal);
    if (imageReview !== session) return;
    const label = {keepLocal: "useLocal", keepRemote: "useRemote"}[advice.recommendation];
    const title = label ? t("imageRecommendation", t(label)) : t("imageUndecided");
    const reasons = element("ul");
    for (const reason of advice.reasons || []) reasons.append(element("li", "", reason));
    output.replaceChildren(element("strong", "", title), element("p", "", advice.summary), reasons);
  } catch (error) {
    if (imageReview === session) output.textContent = t(error.message);
  } finally {
    if (imageReview === session) {
      session.task = null;
      $("image-ask").disabled = false;
    }
  }
}

async function resolveImage(resolution) {
  const session = imageReview;
  if (!session || busy) return;
  if (resolution === "keepLocal" && !await confirm("replaceTitle", "replaceBody", "useLocal")) return;
  if (imageReview !== session) return;
  run("resolveImages", {...imageRequest(session), resolution}, () => $("image-dialog").close(), error => {
    $("image-advice").textContent = t(error.message);
    if (error.message === "conflict_changed") {
      session.task?.abort();
      $("image-dialog").close();
      announce(error.message, true);
    }
  });
}

$("image-ask").addEventListener("click", requestImageAdvice);
$("image-mode").addEventListener("change", renderImagePanes);
$("image-zoom").addEventListener("change", () => { $("image-panes").dataset.zoom = $("image-zoom").value; });
for (const node of document.querySelectorAll("[data-image-choice]")) {
  node.addEventListener("click", () => resolveImage(node.dataset.imageChoice));
}
$("image-dialog").addEventListener("close", () => {
  imageReview?.task?.abort();
  imageReview = null;
  for (const id of ["image-panes", "image-details", "image-facts", "image-advice", "image-file"]) $(id).replaceChildren();
});
