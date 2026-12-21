#!/usr/bin/env bash
# Fail when the iOS app or the Swift engine references a networking or tracking API.
#
#   ios/scripts/check_offline.sh                       # scan the Swift sources
#   ios/scripts/check_offline.sh path/to/VeilScan.app  # also inspect the built binary
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
status=0

# Format markers the engine reads out of a file (XMP namespaces, XML names, and
# the URL prefixes decode scores as text). They are compared, never opened.
markers='http://ns\.adobe\.com/xap/1\.0/|http://ns\.adobe\.com/xmp/extension/|http://www\.w3\.org/XML/1998/namespace|http://www\.w3\.org/2000/xmlns/|"http://"|"https://"|"ftp://"'
banned='URLSession|URLRequest|URLConnection|NWConnection|NWListener|NWBrowser|NWPathMonitor|CFNetwork|CFSocket|CFStream|CFHost|WKWebView|SFSafariViewController|import[[:space:]]+(Network|WebKit|MultipeerConnectivity|CloudKit|StoreKit|AdSupport|AppTrackingTransparency|GameKit)|getaddrinfo|gethostbyname|https?://'

hits="$(grep -R -n -E "$banned" --include='*.swift' "$root/VeilScan" "$root/VeilScanCore/Sources" || true)"
hits="$(printf '%s\n' "$hits" | grep -E -v "$markers" || true)"
if [ -n "$hits" ]; then
    printf '%s\n' "$hits"
    echo "error: a networking or tracking API is referenced in the Swift sources" >&2
    status=1
else
    echo "sources: no networking or tracking API referenced"
fi

if [ "$#" -ge 1 ]; then
    app="$1"
    binary="$app/$(basename "$app" .app)"
    if [ ! -f "$binary" ]; then
        echo "error: no binary at $binary" >&2
        exit 1
    fi
    symbols='NSURLSession|NSURLConnection|_nw_connection|_nw_listener|_nw_path_monitor|_CFSocket|_CFStreamCreatePairWithSocket|_CFHost|_getaddrinfo|_gethostbyname|_socket$|_connect$|WKWebView'
    if nm -u "$binary" | grep -E "$symbols"; then
        echo "error: the app binary imports a networking symbol" >&2
        status=1
    else
        echo "binary: no networking symbol imported"
    fi
    if otool -L "$binary" | grep -E 'Network\.framework|WebKit\.framework|CloudKit\.framework|AdSupport\.framework|AppTrackingTransparency\.framework'; then
        echo "error: the app binary links a networking framework" >&2
        status=1
    else
        echo "binary: no networking framework linked"
    fi
fi

exit "$status"
