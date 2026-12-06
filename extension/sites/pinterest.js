/* Trove 采集 v3 —— Pinterest 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'pinterest',
    flag: 'pinInstalled',
    hosts: /(^|\.)pinterest\.[a-z.]+$/i,
    card: '[data-test-id="pin"], [data-test-id="story-pin"], [data-test-id="closeup-image"], [data-test-id="pin-builder"], [data-test-id^="boardCard-"], [data-test-id="gated-pin-rep"]',
    mark: '[data-test-id="pin"], [data-test-id="story-pin"], [data-test-id^="boardCard-"], [data-test-id="gated-pin-rep"]',
    requireCard: true,
    meta: {
      titleSel: [
        '[data-test-id="truncated-title"]',
        '[data-test-id="pin-title"]',
        '[data-test-id="board-card-title"]',
        '[data-test-id="closeup-title"]',
        'h1'
      ]
    }
  });
})();
