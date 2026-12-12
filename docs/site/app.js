/**
 * @file app.js
 * @brief Progressive enhancement for the OrdnanceMesh site.
 * @details Two small jobs, both optional (the page works without JS):
 *          1. Highlight the download card matching the visitor's OS.
 *          2. Show the latest release tag from the public GitHub API.
 * @note The unauthenticated GitHub API is rate limited (60/hour/IP). If it
 *       fails we just keep the generic "latest release" label; downloads
 *       still work because they use the /releases/latest/download redirect.
 * @author OrdnanceMesh Project
 * @license Apache-2.0
 */
(function () {
  "use strict";

  /**
   * @brief Guess which download card suits this visitor.
   * @return {string} One of android|windows|mac|pi|linux, or "" if unknown.
   * @note iOS is deliberately not matched: it has its own sideload section.
   */
  function guessOs() {
    var ua = navigator.userAgent.toLowerCase();
    if (ua.indexOf("android") >= 0) return "android";
    if (ua.indexOf("windows") >= 0) return "windows";
    if (ua.indexOf("mac os") >= 0 && ua.indexOf("mobile") < 0) return "mac";
    if (ua.indexOf("linux") >= 0) return (ua.indexOf("arm") >= 0 || ua.indexOf("aarch64") >= 0) ? "pi" : "linux";
    return "";
  }

  var os = guessOs();
  if (os) {
    var card = document.querySelector('.card[data-os="' + os + '"]');
    if (card) card.classList.add("match");
  }

  fetch("https://api.github.com/repos/kilodelta8/OrdnanceMesh/releases/latest")
    .then(function (r) { return r.ok ? r.json() : null; })
    .then(function (j) {
      if (j && j.tag_name) document.getElementById("version").textContent = "latest release: " + j.tag_name;
    })
    .catch(function () { /* offline or rate-limited: keep the default label */ });
})();
