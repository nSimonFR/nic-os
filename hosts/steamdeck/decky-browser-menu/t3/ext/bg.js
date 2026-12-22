chrome.runtime.onMessage.addListener((m, s) => { if (m === "close") chrome.tabs.remove(s.tab.id); });
