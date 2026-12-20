package org.hyperpuncher.leantube;

import android.net.Uri;
import android.os.SystemClock;
import android.util.Log;
import androidx.annotation.Nullable;
import androidx.annotation.OptIn;
import androidx.media3.common.C;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.datasource.DataSource;
import androidx.media3.datasource.DataSourceException;
import androidx.media3.datasource.DataSpec;
import androidx.media3.datasource.HttpDataSource;
import androidx.media3.datasource.HttpUtil;
import androidx.media3.datasource.TransferListener;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.net.SocketTimeoutException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;

// Fetches bounded HTTP byte ranges into a reusable memory buffer so:
// - adaptive CDN streams are not throttled like open-ended progressive GETs
// - sockets close immediately after each range (no idle Recv-Q / zero-window stalls)
// - resolved 302 redirect edges are reused across chunks until expiry or error
// - stalled or truncated chunks fail within a total deadline and retry on TCP fallback
@OptIn(markerClass = UnstableApi.class)
final class ChunkedHttpDataSource implements DataSource {
	private static final String TAG = "LeanTube";
	static final int INITIAL_CHUNK_BYTES = 256 * 1024;
	static final int VIDEO_CHUNK_BYTES = 2 * 1024 * 1024;
	static final int AUDIO_CHUNK_BYTES = 256 * 1024;
	private static final long CHUNK_DEADLINE_MS = 15_000L;
	private static final long LOW_SPEED_LIMIT_BPS = 64L * 1024L;
	private static final long LOW_SPEED_TIME_MS = 4_000L;
	private static final int H3_MIN_SAMPLE_BYTES = 512 * 1024;
	private static final long H3_MIN_BYTES_PER_S = 1536L * 1024L;
	private static final long H3_SEVERE_BYTES_PER_S = 512L * 1024L;
	private static final int H3_SLOW_CHUNKS = 2;
	private static final long REDIRECT_TTL_MS = 10L * 60L * 1000L;
	private static final int MAX_ATTEMPTS = 3;

	static final class Factory implements DataSource.Factory {
		private final HttpDataSource.Factory primaryFactory;
		@Nullable private final HttpDataSource.Factory fallbackFactory;
		private final int chunkBytes;
		@Nullable private volatile String userAgent;

		Factory(
			HttpDataSource.Factory primaryFactory,
			@Nullable HttpDataSource.Factory fallbackFactory,
			int chunkBytes
		) {
			this.primaryFactory = primaryFactory;
			this.fallbackFactory = fallbackFactory;
			this.chunkBytes = Math.max(INITIAL_CHUNK_BYTES, chunkBytes);
		}

		void setUserAgent(@Nullable String userAgent) {
			this.userAgent = userAgent;
		}

		@Override
		public DataSource createDataSource() {
			return new ChunkedHttpDataSource(primaryFactory, fallbackFactory, chunkBytes, userAgent);
		}
	}

	private final HttpDataSource.Factory primaryFactory;
	@Nullable private final HttpDataSource.Factory fallbackFactory;
	private final List<TransferListener> transferListeners = new ArrayList<>(2);
	@Nullable private HttpDataSource primary;
	@Nullable private HttpDataSource fallback;
	private boolean useFallback;
	private int slowPrimaryChunks;

	private final int chunkBytes;
	private final Map<String, String> requestHeaders;
	private final byte[] chunkBuf;
	private long chunkBase;
	private int chunkLen;

	@Nullable private DataSpec originalSpec;
	@Nullable private Uri originUri;
	@Nullable private Uri resolvedUri;
	private long resolvedAtMs;
	private long totalLength = C.LENGTH_UNSET;

	@Nullable private Uri lastUri;
	private Map<String, List<String>> lastResponseHeaders = Collections.emptyMap();

	private long position;
	private long remaining;

	private ChunkedHttpDataSource(
		HttpDataSource.Factory primaryFactory,
		@Nullable HttpDataSource.Factory fallbackFactory,
		int chunkBytes,
		@Nullable String userAgent
	) {
		this.primaryFactory = primaryFactory;
		this.fallbackFactory = fallbackFactory;
		this.chunkBytes = chunkBytes;
		this.requestHeaders = userAgent != null && !userAgent.isEmpty()
			? Collections.singletonMap("User-Agent", userAgent)
			: Collections.emptyMap();
		this.chunkBuf = new byte[chunkBytes];
	}

	@Override
	public void addTransferListener(TransferListener transferListener) {
		if (transferListener == null) {
			return;
		}
		transferListeners.add(transferListener);
		if (primary != null) {
			primary.addTransferListener(transferListener);
		}
		if (fallback != null) {
			fallback.addTransferListener(transferListener);
		}
	}

	@Override
	public long open(DataSpec dataSpec) throws IOException {
		close();
		if (originUri == null || !originUri.equals(dataSpec.uri)) {
			originUri = dataSpec.uri;
			resolvedUri = null;
			resolvedAtMs = 0L;
			totalLength = C.LENGTH_UNSET;
			chunkBase = 0L;
			chunkLen = 0;
			useFallback = false;
			slowPrimaryChunks = 0;
			lastUri = dataSpec.uri;
			lastResponseHeaders = Collections.emptyMap();
		}
		originalSpec = dataSpec;
		position = dataSpec.position;
		remaining = dataSpec.length;

		if (totalLength != C.LENGTH_UNSET) {
			if (position >= totalLength) {
				remaining = 0L;
				return 0L;
			}
			if (remaining == C.LENGTH_UNSET) {
				remaining = totalLength - position;
			}
		}

		// Reuse the in-memory chunk when probing or seeking within already-fetched bytes.
		if (position < chunkBase || position >= chunkBase + chunkLen) {
			fetchChunk(position == 0L ? INITIAL_CHUNK_BYTES : chunkBytes);
		}
		return remaining;
	}

	@Override
	public int read(byte[] buffer, int offset, int length) throws IOException {
		if (length == 0) {
			return 0;
		}
		if (remaining == 0L) {
			return C.RESULT_END_OF_INPUT;
		}
		if (totalLength != C.LENGTH_UNSET && position >= totalLength) {
			remaining = 0L;
			return C.RESULT_END_OF_INPUT;
		}
		while (position < chunkBase || position >= chunkBase + chunkLen) {
			if (!fetchChunk(chunkBytes)) {
				return C.RESULT_END_OF_INPUT;
			}
		}
		int chunkOffset = (int) (position - chunkBase);
		int toCopy = Math.min(length, chunkLen - chunkOffset);
		if (remaining != C.LENGTH_UNSET && toCopy > remaining) {
			toCopy = (int) remaining;
		}
		System.arraycopy(chunkBuf, chunkOffset, buffer, offset, toCopy);
		position += toCopy;
		if (remaining != C.LENGTH_UNSET) {
			remaining -= toCopy;
		}
		return toCopy;
	}

	@Nullable
	@Override
	public Uri getUri() {
		return lastUri;
	}

	@Override
	public Map<String, List<String>> getResponseHeaders() {
		return lastResponseHeaders;
	}

	@Override
	public void close() {
		originalSpec = null;
		position = 0L;
		remaining = 0L;
	}

	private HttpDataSource getUpstream(boolean fallbackTransport) {
		if (fallbackTransport && fallbackFactory != null) {
			if (fallback == null) {
				fallback = fallbackFactory.createDataSource();
				attachListeners(fallback);
			}
			return fallback;
		}
		if (primary == null) {
			primary = primaryFactory.createDataSource();
			attachListeners(primary);
		}
		return primary;
	}

	private void attachListeners(HttpDataSource source) {
		for (TransferListener listener : transferListeners) {
			source.addTransferListener(listener);
		}
	}

	private boolean fetchChunk(int maxChunkBytes) throws IOException {
		if (originalSpec == null) {
			return false;
		}
		if (totalLength != C.LENGTH_UNSET && position >= totalLength) {
			remaining = 0L;
			return false;
		}

		long want = remaining == C.LENGTH_UNSET ? maxChunkBytes : Math.min(remaining, maxChunkBytes);
		if (totalLength != C.LENGTH_UNSET) {
			want = Math.min(want, totalLength - position);
		}
		if (want <= 0L) {
			remaining = 0L;
			return false;
		}
		int wantBytes = (int) want;
		IOException lastError = null;
		boolean tryFallback = useFallback;

		for (int attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
			if (Thread.currentThread().isInterrupted()) {
				throw new InterruptedIOException("Chunk fetch interrupted");
			}

			long nowMs = SystemClock.elapsedRealtime();
			boolean usingResolved = resolvedUri != null && (nowMs - resolvedAtMs) < REDIRECT_TTL_MS;
			Uri targetUri = usingResolved ? resolvedUri : originalSpec.uri;
			boolean fallbackNow = tryFallback && fallbackFactory != null;
			HttpDataSource upstream = getUpstream(fallbackNow);

			DataSpec.Builder specBuilder = originalSpec.buildUpon()
				.setUri(targetUri)
				.setPosition(position)
				.setLength(wantBytes);
			if (!requestHeaders.isEmpty()) {
				specBuilder.setHttpRequestHeaders(requestHeaders);
			}
			DataSpec chunkSpec = specBuilder.build();

			long startedAtMs = SystemClock.elapsedRealtime();
			try {
				long opened = upstream.open(chunkSpec);
				Map<String, List<String>> headers = upstream.getResponseHeaders();
				Uri finalUri = upstream.getUri();
				long bodyStartedAtMs = SystemClock.elapsedRealtime();
				int bytesRead = 0;

				if (opened != 0L) {
					while (bytesRead < wantBytes) {
						if (Thread.currentThread().isInterrupted()) {
							throw new InterruptedIOException("Chunk read interrupted");
						}
						if (SystemClock.elapsedRealtime() - startedAtMs > CHUNK_DEADLINE_MS) {
							throw new SocketTimeoutException("Chunk transfer deadline exceeded");
						}
						int n = upstream.read(chunkBuf, bytesRead, wantBytes - bytesRead);
						if (n == C.RESULT_END_OF_INPUT) {
							break;
						}
						if (n > 0) {
							bytesRead += n;
						}
						long bodyElapsedMs = SystemClock.elapsedRealtime() - bodyStartedAtMs;
						if (bodyElapsedMs >= LOW_SPEED_TIME_MS
							&& (bytesRead * 1000L) / bodyElapsedMs < LOW_SPEED_LIMIT_BPS) {
							throw new SocketTimeoutException("Chunk transfer stalled");
						}
					}
				}

				String contentRange = getHeader(headers, "Content-Range");
				long docSize = HttpUtil.getDocumentSize(contentRange);
				if (docSize != C.LENGTH_UNSET) {
					if (totalLength != C.LENGTH_UNSET && totalLength != docSize) {
						throw new IOException("Mismatched Content-Range total");
					}
					totalLength = docSize;
					if (remaining == C.LENGTH_UNSET) {
						remaining = Math.max(0L, totalLength - position);
					}
					if (opened == 0L && position >= totalLength) {
						remaining = 0L;
						recordResponse(targetUri, finalUri, headers);
						return false;
					}
					long expected = Math.min(wantBytes, Math.max(0L, totalLength - position));
					if (!matchesRangeStart(contentRange, position) || bytesRead != expected) {
						throw new IOException("Truncated range response");
					}
				} else {
					if (opened != C.LENGTH_UNSET && bytesRead < Math.min(opened, wantBytes)) {
						throw new IOException("Truncated chunk response");
					}
					if (bytesRead < wantBytes) {
						totalLength = position + bytesRead;
						if (remaining == C.LENGTH_UNSET) {
							remaining = bytesRead;
						}
					}
				}

				recordResponse(targetUri, finalUri, headers);
				if (fallbackNow) {
					useFallback = true;
					slowPrimaryChunks = 0;
				} else {
					checkPrimaryThroughput(bytesRead, SystemClock.elapsedRealtime() - startedAtMs);
				}
				chunkBase = position;
				chunkLen = bytesRead;
				if (bytesRead == 0) {
					remaining = 0L;
					return false;
				}
				return true;
			} catch (IOException e) {
				if (isInterruptedError(e)) {
					throw e;
				}
				lastError = e;
				long elapsedMs = SystemClock.elapsedRealtime() - startedAtMs;
				int statusCode = e instanceof HttpDataSource.InvalidResponseCodeException
					? ((HttpDataSource.InvalidResponseCodeException) e).responseCode
					: -1;
				int reason = e instanceof DataSourceException
					? ((DataSourceException) e).reason
					: -1;
				Log.w(
					TAG,
					"Chunk fetch retry=" + (attempt + 1)
						+ " pos=" + position
						+ " elapsedMs=" + elapsedMs
						+ " status=" + statusCode
						+ " reason=" + reason
						+ " fallback=" + fallbackNow
				);
				resolvedUri = null;
				resolvedAtMs = 0L;
				if (usingResolved) {
					continue;
				}
				if (!isRetryable(e)) {
					throw e;
				}
				if (fallbackFactory != null) {
					tryFallback = true;
				}
			} finally {
				try {
					upstream.close();
				} catch (IOException ignored) {
				}
			}
		}

		if (lastError != null) {
			throw lastError;
		}
		return false;
	}

	private void checkPrimaryThroughput(int bytesRead, long elapsedMs) {
		if (fallbackFactory == null || bytesRead < H3_MIN_SAMPLE_BYTES) {
			return;
		}
		long bytesPerSec = (bytesRead * 1000L) / Math.max(1L, elapsedMs);
		if (bytesPerSec >= H3_MIN_BYTES_PER_S) {
			slowPrimaryChunks = 0;
			return;
		}
		slowPrimaryChunks += 1;
		if (bytesPerSec < H3_SEVERE_BYTES_PER_S || slowPrimaryChunks >= H3_SLOW_CHUNKS) {
			useFallback = true;
			slowPrimaryChunks = 0;
			resolvedUri = null;
			resolvedAtMs = 0L;
			Log.w(TAG, "Slow HTTP/3 (" + (bytesPerSec / 1024L) + " KiB/s), falling back to TCP");
		}
	}

	private void recordResponse(
		Uri targetUri,
		@Nullable Uri finalUri,
		@Nullable Map<String, List<String>> headers
	) {
		if (finalUri != null && "https".equalsIgnoreCase(finalUri.getScheme())) {
			if (originalSpec != null && !finalUri.equals(originalSpec.uri)) {
				resolvedUri = finalUri;
				resolvedAtMs = SystemClock.elapsedRealtime();
			}
			lastUri = finalUri;
		} else {
			lastUri = targetUri;
		}
		lastResponseHeaders = headers != null ? headers : Collections.emptyMap();
	}

	private static boolean isInterruptedError(Throwable error) {
		if (Thread.currentThread().isInterrupted()) {
			return true;
		}
		for (Throwable cur = error; cur != null; cur = cur.getCause()) {
			if (cur instanceof InterruptedIOException || cur instanceof InterruptedException) {
				return true;
			}
		}
		return false;
	}

	private static boolean isRetryable(IOException error) {
		if (error instanceof HttpDataSource.CleartextNotPermittedException) {
			return false;
		}
		if (error instanceof HttpDataSource.InvalidResponseCodeException) {
			int code = ((HttpDataSource.InvalidResponseCodeException) error).responseCode;
			return code == 429 || code == 500 || code == 502 || code == 503 || code == 504;
		}
		return true;
	}

	@Nullable
	private static String getHeader(@Nullable Map<String, List<String>> headers, String name) {
		if (headers == null) {
			return null;
		}
		for (Map.Entry<String, List<String>> entry : headers.entrySet()) {
			if (name.equalsIgnoreCase(entry.getKey())) {
				List<String> values = entry.getValue();
				if (values != null && !values.isEmpty()) {
					return values.get(0);
				}
			}
		}
		return null;
	}

	private static boolean matchesRangeStart(@Nullable String contentRange, long expectedStart) {
		if (contentRange == null) {
			return false;
		}
		String trimmed = contentRange.trim();
		if (!trimmed.regionMatches(true, 0, "bytes ", 0, 6)) {
			return false;
		}
		int dash = trimmed.indexOf('-', 6);
		if (dash <= 6) {
			return false;
		}
		try {
			return Long.parseLong(trimmed.substring(6, dash).trim()) == expectedStart;
		} catch (NumberFormatException ignored) {
			return false;
		}
	}
}
