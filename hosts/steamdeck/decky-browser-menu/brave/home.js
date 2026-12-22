// Loaded first: go straight to this account's own homepage when launch.sh passes one.
if (/^#https?:/.test(location.hash)) location.replace(location.hash.slice(1));
