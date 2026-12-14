package org.hyperpuncher.leantube;

import android.content.Context;
import android.net.http.HttpEngine;
import android.os.Build;
import android.os.ext.SdkExtensions;
import android.util.Log;
import androidx.annotation.Nullable;
import androidx.annotation.RequiresApi;
import androidx.annotation.RequiresExtension;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URI;
import java.net.URL;
import java.nio.charset.StandardCharsets;

public final class LeanTubeHttp {
	private static final String TAG = "LeanTube";
	private static final int MAX_REDIRECTS = 5;

	private static final Object engineLock = new Object();
	@Nullable private static volatile Object sharedEngine;

	private LeanTubeHttp() {}

	static boolean hasHttpEngine() {
		return Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
			&& SdkExtSupport.hasHttpEngine();
	}

	@RequiresApi(Build.VERSION_CODES.R)
	private static final class SdkExtSupport {
		static boolean hasHttpEngine() {
			return SdkExtensions.getExtensionVersion(Build.VERSION_CODES.S) >= 7;
		}
	}

	@RequiresExtension(extension = Build.VERSION_CODES.S, version = 7)
	private static final class HttpEngineSupport {
		static Object create(Context context) {
			return new HttpEngine.Builder(context.getApplicationContext())
				.setUserAgent("leantube")
				.setEnableQuic(true)
				.setEnableHttp2(true)
				.setEnableHttpCache(HttpEngine.Builder.HTTP_CACHE_DISABLED, 0L)
				.build();
		}

		static HttpURLConnection openConnection(Object engine, URL url) throws IOException {
			return (HttpURLConnection) ((HttpEngine) engine).openConnection(url);
		}

		static void shutdown(Object engine) {
			try {
				((HttpEngine) engine).shutdown();
			} catch (Throwable ignored) {
			}
		}
	}

	// Initialize one shared HttpEngine (HTTP/3 + HTTP/2 + pooled TLS/DNS) for API, images, and ExoPlayer.
	static void init(Context context) {
		if (!hasHttpEngine() || sharedEngine != null) {
			return;
		}
		synchronized (engineLock) {
			if (sharedEngine != null) {
				return;
			}
			try {
				sharedEngine = HttpEngineSupport.create(context);
			} catch (Throwable t) {
				sharedEngine = null;
				Log.w(TAG, "HttpEngine unavailable err=" + t.getClass().getSimpleName());
			}
		}
	}

	@Nullable
	static Object getHttpEngine() {
		return sharedEngine;
	}

	static void shutdown() {
		Object engine;
		synchronized (engineLock) {
			engine = sharedEngine;
			sharedEngine = null;
		}
		if (engine != null && hasHttpEngine()) {
			HttpEngineSupport.shutdown(engine);
		}
	}

	private static HttpURLConnection openConnection(URL url) throws IOException {
		Object engine = sharedEngine;
		if (engine != null && hasHttpEngine()) {
			return HttpEngineSupport.openConnection(engine, url);
		}
		return (HttpURLConnection) url.openConnection();
	}

	// Returns a byte array whose first 4 bytes are the big-endian HTTP status code,
	// followed by the response body bytes. Returns null on transport failure.
	public static byte[] request(
		String urlStr,
		String postBody,
		String[] headers,
		int timeoutMs,
		boolean followRedirects
	) {
		if (urlStr == null || !urlStr.startsWith("https://") || timeoutMs <= 0) {
			return null;
		}
		String currentUrl = urlStr;
		for (int attempt = 0; attempt <= (followRedirects ? MAX_REDIRECTS : 0); attempt++) {
			HttpURLConnection conn = null;
			try {
				URI uri = URI.create(currentUrl);
				URL url = uri.toURL();
				conn = openConnection(url);
				conn.setInstanceFollowRedirects(false);
				conn.setConnectTimeout(Math.min(5000, timeoutMs));
				conn.setReadTimeout(timeoutMs);
				conn.setRequestProperty("User-Agent", "leantube");

				if (headers != null) {
					for (String header : headers) {
						if (header == null) {
							continue;
						}
						int colon = header.indexOf(':');
						if (colon > 0) {
							String name = header.substring(0, colon).trim();
							String value = header.substring(colon + 1).trim();
							if (!name.isEmpty()) {
								conn.setRequestProperty(name, value);
							}
						}
					}
				}

				if (postBody != null) {
					conn.setRequestMethod("POST");
					conn.setDoOutput(true);
					byte[] bodyBytes = postBody.getBytes(StandardCharsets.UTF_8);
					conn.setFixedLengthStreamingMode(bodyBytes.length);
					try (OutputStream out = conn.getOutputStream()) {
						out.write(bodyBytes);
					}
				} else {
					conn.setRequestMethod("GET");
				}

				int status = conn.getResponseCode();
				if (followRedirects
					&& (status == 301 || status == 302 || status == 303 || status == 307 || status == 308)) {
					String location = conn.getHeaderField("Location");
					drainAndClose(conn);
					if (location == null || location.isEmpty()) {
						return null;
					}
					URI resolved = uri.resolve(location);
					if (!"https".equalsIgnoreCase(resolved.getScheme())) {
						return null;
					}
					currentUrl = resolved.toString();
					continue;
				}

				InputStream in = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
				ByteArrayOutputStream out = new ByteArrayOutputStream(4096);
				out.write((status >>> 24) & 0xff);
				out.write((status >>> 16) & 0xff);
				out.write((status >>> 8) & 0xff);
				out.write(status & 0xff);
				if (in != null) {
					try (InputStream stream = in) {
						byte[] buf = new byte[16384];
						int n;
						while ((n = stream.read(buf)) >= 0) {
							if (n > 0) {
								out.write(buf, 0, n);
							}
						}
					}
				} else {
					conn.disconnect();
				}
				return out.toByteArray();
			} catch (IOException e) {
				if (conn != null) {
					conn.disconnect();
				}
				return null;
			}
		}
		return null;
	}

	private static void drainAndClose(HttpURLConnection conn) {
		try (InputStream stream = conn.getInputStream()) {
			if (stream == null) {
				return;
			}
			byte[] buf = new byte[1024];
			while (stream.read(buf) >= 0) {
				// Return socket cleanly to the keep-alive pool.
			}
		} catch (IOException ignored) {
		}
	}
}
