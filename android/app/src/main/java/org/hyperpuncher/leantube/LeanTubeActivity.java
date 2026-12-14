package org.hyperpuncher.leantube;

import android.content.Context;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.PixelFormat;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.net.Uri;
import android.net.http.HttpEngine;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.os.ext.SdkExtensions;
import android.util.Log;
import android.view.Display;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.SurfaceView;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import android.widget.FrameLayout;
import android.widget.RelativeLayout;
import androidx.annotation.Nullable;
import androidx.annotation.OptIn;
import androidx.annotation.RequiresApi;
import androidx.annotation.RequiresExtension;
import androidx.media3.common.AudioAttributes;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MediaItem;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.PlaybackParameters;
import androidx.media3.common.Player;
import androidx.media3.common.Tracks;
import androidx.media3.common.VideoSize;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.datasource.DataSourceException;
import androidx.media3.datasource.DefaultHttpDataSource;
import androidx.media3.datasource.HttpDataSource;
import androidx.media3.datasource.HttpEngineDataSource;
import androidx.media3.exoplayer.DefaultLoadControl;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.analytics.AnalyticsListener;
import androidx.media3.exoplayer.source.LoadEventInfo;
import androidx.media3.exoplayer.source.MediaLoadData;
import androidx.media3.exoplayer.source.MediaSource;
import androidx.media3.exoplayer.source.MergingMediaSource;
import androidx.media3.exoplayer.source.ProgressiveMediaSource;
import androidx.media3.ui.AspectRatioFrameLayout;
import java.io.IOException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.libsdl.app.SDLActivity;
import org.libsdl.app.SDLSurface;

@OptIn(markerClass = UnstableApi.class)
public class LeanTubeActivity extends SDLActivity {
	private static final String TAG = "LeanTube";

	private static final long FLAG_READY = 1L << 0;
	private static final long FLAG_BUFFERING = 1L << 1;
	private static final long FLAG_ENDED = 1L << 2;
	private static final long FLAG_PLAYING = 1L << 3;
	private static final long FLAG_ERROR = 1L << 4;
	private static final long FLAG_ACTIVE = 1L << 5;

	private static final String[] CODEC_MIMES = {
		"video/avc",
		"video/hevc",
		"video/x-vnd.on2.vp9",
		"video/av01",
	};

	private static final int[][] VIDEO_TIERS = {
		{3840, 2160, 60},
		{3840, 2160, 30},
		{2560, 1440, 60},
		{2560, 1440, 30},
		{1920, 1080, 60},
		{1920, 1080, 30},
		{1280, 720, 60},
		{1280, 720, 30},
	};

	private static native void nativeWakeUI();

	private final Handler mainHandler = new Handler(Looper.getMainLooper());
	private FrameLayout videoContainer;
	private AspectRatioFrameLayout aspectFrame;
	private SurfaceView videoSurface;
	private ExoPlayer exoPlayer;
	@Nullable private Object httpEngine;
	@Nullable private ExecutorService httpExecutor;
	@Nullable private ProgressiveMediaSource.Factory videoSourceFactory;
	@Nullable private ProgressiveMediaSource.Factory audioSourceFactory;
	private long bufferingStartedAtMs;

	@Nullable private OnBackInvokedCallback backCallback;
	private final Runnable backUpRunnable = () -> onNativeKeyUp(KeyEvent.KEYCODE_BACK);
	private int originalDisplayModeId = -1;
	private float appliedFrameRate = 0f;

	private volatile long snapFlags;
	private volatile long snapPositionMs;
	private volatile long snapDurationMs;
	private volatile long snapBufferedMs;
	private volatile long snapWidth;
	private volatile long snapHeight;
	private volatile long snapSerial;

	private final Runnable pollRunnable = new Runnable() {
		@Override
		public void run() {
			if (exoPlayer != null && (snapFlags & FLAG_ACTIVE) != 0) {
				long pos = exoPlayer.getCurrentPosition();
				long dur = exoPlayer.getDuration();
				long buf = exoPlayer.getBufferedPosition();
				snapPositionMs = Math.max(0L, pos);
				snapDurationMs = dur == C.TIME_UNSET ? 0L : Math.max(0L, dur);
				snapBufferedMs = Math.max(0L, buf);
				mainHandler.postDelayed(this, 100);
			}
		}
	};

	private static void safeWake() {
		try {
			nativeWakeUI();
		} catch (UnsatisfiedLinkError ignored) {
		}
	}

	@Override
	protected String[] getLibraries() {
		return new String[] {
			"SDL3",
			"SDL3_ttf",
			"SDL3_image",
			"main",
		};
	}

	@Override
	protected SDLSurface createSDLSurface(Context context) {
		SDLSurface surface = new SDLSurface(context) {
			@Override
			public WindowInsets onApplyWindowInsets(View v, WindowInsets insets) {
				if (Build.VERSION.SDK_INT >= 30) {
					// Strip gesture/tappable zones once so SDL's safe area tracks only display cutout
					// and visible system bars while preserving SDL's IME visibility handling.
					WindowInsets visual = new WindowInsets.Builder(insets)
						.setInsets(
							WindowInsets.Type.systemGestures()
								| WindowInsets.Type.mandatorySystemGestures()
								| WindowInsets.Type.tappableElement(),
							Insets.NONE
						)
						.build();
					super.onApplyWindowInsets(v, visual);
					return insets;
				}
				return super.onApplyWindowInsets(v, insets);
			}

			@Override
			protected void enableSensor(int sensortype, boolean enabled) {
				// LeanTube does not use accelerometer input; avoid 70Hz idle sensor wakeups.
			}
		};
		// Place the translucent SDL3/Clay overlay directly above the hardware video SurfaceView.
		surface.setZOrderMediaOverlay(true);
		surface.getHolder().setFormat(PixelFormat.TRANSLUCENT);
		return surface;
	}

	@Override
	protected void onCreate(Bundle savedInstanceState) {
		super.onCreate(savedInstanceState);
		if (mLayout != null) {
			videoContainer = new FrameLayout(this);
			videoContainer.setBackgroundColor(Color.BLACK);
			videoContainer.setFocusable(false);
			videoContainer.setVisibility(View.GONE);

			aspectFrame = new AspectRatioFrameLayout(this);
			aspectFrame.setResizeMode(AspectRatioFrameLayout.RESIZE_MODE_FIT);
			aspectFrame.setFocusable(false);

			videoSurface = new SurfaceView(this);
			videoSurface.setFocusable(false);
			videoSurface.setVisibility(View.GONE);
			aspectFrame.addView(
				videoSurface,
				new FrameLayout.LayoutParams(
					ViewGroup.LayoutParams.MATCH_PARENT,
					ViewGroup.LayoutParams.MATCH_PARENT
				)
			);

			FrameLayout.LayoutParams aspectParams = new FrameLayout.LayoutParams(
				ViewGroup.LayoutParams.MATCH_PARENT,
				ViewGroup.LayoutParams.MATCH_PARENT,
				Gravity.CENTER
			);
			videoContainer.addView(aspectFrame, aspectParams);

			RelativeLayout.LayoutParams containerParams = new RelativeLayout.LayoutParams(
				ViewGroup.LayoutParams.MATCH_PARENT,
				ViewGroup.LayoutParams.MATCH_PARENT
			);
			mLayout.addView(videoContainer, 0, containerParams);
		}
		// Android 13+ predictive back bypasses KEYCODE_BACK unless a callback is registered.
		if (Build.VERSION.SDK_INT >= 33) {
			backCallback = () -> {
				mainHandler.removeCallbacks(backUpRunnable);
				onNativeKeyDown(KeyEvent.KEYCODE_BACK);
				mainHandler.postDelayed(backUpRunnable, 50);
			};
			getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
				OnBackInvokedDispatcher.PRIORITY_DEFAULT,
				backCallback
			);
		}
	}

	@Override
	public boolean dispatchKeyEvent(KeyEvent event) {
		// SDLActivity passes through volume up/down, but not mute.
		if (event.getKeyCode() == KeyEvent.KEYCODE_VOLUME_MUTE) {
			return false;
		}
		return super.dispatchKeyEvent(event);
	}

	@Override
	protected void onPause() {
		if (exoPlayer != null) {
			exoPlayer.setPlayWhenReady(false);
		}
		super.onPause();
	}

	@Override
	protected void onDestroy() {
		mainHandler.removeCallbacks(backUpRunnable);
		if (Build.VERSION.SDK_INT >= 33 && backCallback != null) {
			getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback(backCallback);
			backCallback = null;
		}
		mainHandler.removeCallbacks(pollRunnable);
		restoreDisplayMode();
		if (exoPlayer != null) {
			exoPlayer.release();
			exoPlayer = null;
		}
		if (httpEngine != null && hasHttpEngine()) {
			HttpEngineSupport.shutdown(httpEngine);
			httpEngine = null;
		}
		if (httpExecutor != null) {
			httpExecutor.shutdown();
			httpExecutor = null;
		}
		videoSourceFactory = null;
		audioSourceFactory = null;
		super.onDestroy();
	}

	private ExoPlayer ensurePlayer() {
		if (exoPlayer != null) {
			return exoPlayer;
		}
		DefaultRenderersFactory renderersFactory = new DefaultRenderersFactory(this)
			.setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_OFF)
			.setEnableDecoderFallback(true);
		AudioAttributes audioAttributes = new AudioAttributes.Builder()
			.setUsage(C.USAGE_MEDIA)
			.setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
			.build();
		DefaultLoadControl loadControl = new DefaultLoadControl.Builder()
			.setBufferDurationsMs(15_000, 30_000, 1_000, 2_000)
			.build();
		exoPlayer = new ExoPlayer.Builder(this, renderersFactory)
			.setLoadControl(loadControl)
			.setAudioAttributes(audioAttributes, true)
			.setVideoChangeFrameRateStrategy(C.VIDEO_CHANGE_FRAME_RATE_STRATEGY_ONLY_IF_SEAMLESS)
			.build();
		exoPlayer.addListener(new Player.Listener() {
			@Override
			public void onPlaybackStateChanged(int playbackState) {
				long nowMs = SystemClock.elapsedRealtime();
				long flags = snapFlags & ~(FLAG_READY | FLAG_BUFFERING | FLAG_ENDED);
				if (playbackState == Player.STATE_READY) {
					flags |= FLAG_READY;
					if (bufferingStartedAtMs > 0L) {
						long waitMs = nowMs - bufferingStartedAtMs;
						bufferingStartedAtMs = 0L;
						if (waitMs >= 500L && exoPlayer != null) {
							Log.i(
								TAG,
								"ExoPlayer ready after " + waitMs + "ms"
									+ " pos=" + exoPlayer.getCurrentPosition()
									+ " buf=" + exoPlayer.getBufferedPosition()
							);
						}
					}
				} else if (playbackState == Player.STATE_BUFFERING) {
					flags |= FLAG_BUFFERING;
					if (bufferingStartedAtMs == 0L) {
						bufferingStartedAtMs = nowMs;
					}
				} else if (playbackState == Player.STATE_ENDED) {
					flags |= FLAG_ENDED;
					bufferingStartedAtMs = 0L;
				} else {
					bufferingStartedAtMs = 0L;
				}
				snapFlags = flags;
				if (exoPlayer != null) {
					long dur = exoPlayer.getDuration();
					if (dur != C.TIME_UNSET && dur > 0) {
						snapDurationMs = dur;
					}
					snapPositionMs = Math.max(0L, exoPlayer.getCurrentPosition());
					snapBufferedMs = Math.max(0L, exoPlayer.getBufferedPosition());
				}
				safeWake();
			}

			@Override
			public void onIsPlayingChanged(boolean isPlaying) {
				if (isPlaying) {
					snapFlags |= FLAG_PLAYING;
				} else {
					snapFlags &= ~FLAG_PLAYING;
				}
				safeWake();
			}

			@Override
			public void onVideoSizeChanged(VideoSize videoSize) {
				if (videoSize.width > 0 && videoSize.height > 0) {
					snapWidth = videoSize.width;
					snapHeight = videoSize.height;
					if (aspectFrame != null) {
						float ratio = (videoSize.width * videoSize.pixelWidthHeightRatio) / videoSize.height;
						if (ratio > 0f) {
							aspectFrame.setAspectRatio(ratio);
						}
					}
				}
				if (exoPlayer != null) {
					updateFrameRateFromTracks(exoPlayer.getCurrentTracks());
				}
				safeWake();
			}

			@Override
			public void onTracksChanged(Tracks tracks) {
				updateFrameRateFromTracks(tracks);
			}

			@Override
			public void onPlayerError(PlaybackException error) {
				Throwable cause = error.getCause();
				String causeName = cause != null ? cause.getClass().getSimpleName() : "none";
				Log.e(
					TAG,
					"ExoPlayer error code=" + error.errorCode
						+ " name=" + error.getErrorCodeName()
						+ " cause=" + causeName
				);
				snapFlags |= FLAG_ERROR;
				safeWake();
			}
		});
		exoPlayer.addAnalyticsListener(new AnalyticsListener() {
			@Override
			public void onLoadError(
				EventTime eventTime,
				LoadEventInfo loadEventInfo,
				MediaLoadData mediaLoadData,
				IOException error,
				boolean wasCanceled
			) {
				int statusCode = error instanceof HttpDataSource.InvalidResponseCodeException
					? ((HttpDataSource.InvalidResponseCodeException) error).responseCode
					: -1;
				int reason = error instanceof DataSourceException
					? ((DataSourceException) error).reason
					: -1;
				Log.w(
					TAG,
					"ExoPlayer loadError trackType=" + mediaLoadData.trackType
						+ " canceled=" + wasCanceled
						+ " status=" + statusCode
						+ " reason=" + reason
				);
			}
		});
		return exoPlayer;
	}

	private static boolean hasHttpEngine() {
		return Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
			&& SdkExtSupport.hasHttpEngine();
	}

	@RequiresApi(Build.VERSION_CODES.R)
	private static final class SdkExtSupport {
		static boolean hasHttpEngine() {
			return SdkExtensions.getExtensionVersion(Build.VERSION_CODES.S) >= 7;
		}
	}

	private void ensureMediaSourceFactories() {
		if (videoSourceFactory != null && audioSourceFactory != null) {
			return;
		}
		DefaultHttpDataSource.Factory tcpFactory = new DefaultHttpDataSource.Factory()
			.setUserAgent("leantube")
			.setAllowCrossProtocolRedirects(true)
			.setConnectTimeoutMs(5000)
			.setReadTimeoutMs(5000);

		HttpDataSource.Factory primaryFactory = tcpFactory;
		HttpDataSource.Factory fallbackFactory = null;
		if (hasHttpEngine()) {
			try {
				httpEngine = HttpEngineSupport.create(getApplicationContext());
				httpExecutor = Executors.newCachedThreadPool(r -> {
					Thread t = new Thread(r, "LeanTube-HTTP");
					t.setDaemon(true);
					return t;
				});
				primaryFactory = HttpEngineSupport.createFactory(httpEngine, httpExecutor);
				fallbackFactory = tcpFactory;
				Log.i(TAG, "ExoPlayer HTTP transport=HttpEngine(HTTP/3+HTTP/2) fallback=TCP");
			} catch (Throwable t) {
				httpEngine = null;
				if (httpExecutor != null) {
					httpExecutor.shutdown();
					httpExecutor = null;
				}
				Log.w(TAG, "HttpEngine unavailable err=" + t.getClass().getSimpleName());
			}
		} else {
			Log.i(TAG, "ExoPlayer HTTP transport=DefaultHttpDataSource(TCP)");
		}
		videoSourceFactory = new ProgressiveMediaSource.Factory(
			new ChunkedHttpDataSource.Factory(
				primaryFactory,
				fallbackFactory,
				ChunkedHttpDataSource.VIDEO_CHUNK_BYTES
			)
		);
		audioSourceFactory = new ProgressiveMediaSource.Factory(
			new ChunkedHttpDataSource.Factory(
				primaryFactory,
				fallbackFactory,
				ChunkedHttpDataSource.AUDIO_CHUNK_BYTES
			)
		);
	}

	@RequiresExtension(extension = Build.VERSION_CODES.S, version = 7)
	private static final class HttpEngineSupport {
		static Object create(Context context) {
			return new HttpEngine.Builder(context)
				.setUserAgent("leantube")
				.setEnableQuic(true)
				.setEnableHttp2(true)
				.setEnableHttpCache(HttpEngine.Builder.HTTP_CACHE_DISABLED, 0L)
				.build();
		}

		static HttpDataSource.Factory createFactory(Object engine, ExecutorService executor) {
			return new HttpEngineDataSource.Factory((HttpEngine) engine, executor)
				.setUserAgent("leantube")
				.setConnectionTimeoutMs(5000)
				.setReadTimeoutMs(3000)
				.setResetTimeoutOnRedirects(true);
		}

		static void shutdown(Object engine) {
			try {
				((HttpEngine) engine).shutdown();
			} catch (Throwable ignored) {
			}
		}
	}

	private void updateFrameRateFromTracks(Tracks tracks) {
		// Android 11+ handles seamless frame-rate matching via Surface.setFrameRate inside Media3.
		// On Android 10 (API 29), fall back to matching Display.Mode at the current resolution.
		if (Build.VERSION.SDK_INT >= 30 || tracks == null) {
			return;
		}
		float fps = 0f;
		for (Tracks.Group group : tracks.getGroups()) {
			if (group.getType() != C.TRACK_TYPE_VIDEO) {
				continue;
			}
			for (int i = 0; i < group.length; i++) {
				if (group.isTrackSelected(i)) {
					Format fmt = group.getTrackFormat(i);
					if (fmt.frameRate > 1f) {
						fps = fmt.frameRate;
						break;
					}
				}
			}
			if (fps > 1f) {
				break;
			}
		}
		if (fps <= 1f || Math.abs(fps - appliedFrameRate) < 0.05f) {
			return;
		}
		WindowManager wm = getWindowManager();
		Display display = wm != null ? wm.getDefaultDisplay() : null;
		if (display == null) {
			return;
		}
		Display.Mode current = display.getMode();
		if (current == null) {
			return;
		}
		if (originalDisplayModeId < 0) {
			originalDisplayModeId = current.getModeId();
		}
		Display.Mode best = null;
		float bestScore = Float.MAX_VALUE;
		for (Display.Mode mode : display.getSupportedModes()) {
			if (mode.getPhysicalWidth() != current.getPhysicalWidth()
				|| mode.getPhysicalHeight() != current.getPhysicalHeight()) {
				continue;
			}
			float rate = mode.getRefreshRate();
			float multiple = Math.max(1f, Math.round(rate / fps));
			float diff = Math.abs(rate - fps * multiple);
			if (diff <= 0.1f) {
				float score = diff + (multiple - 1f) * 0.5f;
				if (score < bestScore) {
					bestScore = score;
					best = mode;
				}
			}
		}
		if (best != null && best.getModeId() != current.getModeId()) {
			WindowManager.LayoutParams lp = getWindow().getAttributes();
			lp.preferredDisplayModeId = best.getModeId();
			getWindow().setAttributes(lp);
		}
		appliedFrameRate = fps;
	}

	private void restoreDisplayMode() {
		if (originalDisplayModeId >= 0) {
			WindowManager.LayoutParams lp = getWindow().getAttributes();
			lp.preferredDisplayModeId = originalDisplayModeId;
			getWindow().setAttributes(lp);
			originalDisplayModeId = -1;
		}
		appliedFrameRate = 0f;
	}

	// Called from Odin via JNI on startup to query real hardware MediaCodec ceilings.
	public int[] playerQueryCodecLimits() {
		int[] limits = new int[CODEC_MIMES.length * 3];
		MediaCodecInfo[] infos = new MediaCodecList(MediaCodecList.REGULAR_CODECS).getCodecInfos();
		for (int i = 0; i < CODEC_MIMES.length; i++) {
			String mime = CODEC_MIMES[i];
			int bestW = 0;
			int bestH = 0;
			int bestFps = 0;
			for (MediaCodecInfo info : infos) {
				if (info.isEncoder() || info.isSoftwareOnly()) {
					continue;
				}
				MediaCodecInfo.CodecCapabilities caps;
				try {
					caps = info.getCapabilitiesForType(mime);
				} catch (IllegalArgumentException ignored) {
					continue;
				}
				MediaCodecInfo.VideoCapabilities videoCaps = caps.getVideoCapabilities();
				if (videoCaps == null) {
					continue;
				}
				for (int[] tier : VIDEO_TIERS) {
					int w = tier[0];
					int h = tier[1];
					int fps = tier[2];
					if (videoCaps.areSizeAndRateSupported(w, h, fps)) {
						long bestScore = (long) bestW * bestH * Math.max(bestFps, 1);
						long score = (long) w * h * fps;
						if (score > bestScore) {
							bestW = w;
							bestH = h;
							bestFps = fps;
						}
						break;
					}
				}
			}
			limits[i * 3] = bestW;
			limits[i * 3 + 1] = bestH;
			limits[i * 3 + 2] = bestFps;
		}
		return limits;
	}

	public void playerLoad(
		final String videoUrl,
		final String audioUrl,
		final long positionMs,
		final boolean startPaused,
		final float rate,
		final long serial
	) {
		snapSerial = serial;
		snapFlags = FLAG_ACTIVE | FLAG_BUFFERING;
		snapPositionMs = Math.max(0L, positionMs);
		snapDurationMs = 0L;
		snapBufferedMs = 0L;
		snapWidth = 0L;
		snapHeight = 0L;

		mainHandler.post(() -> {
			if (snapSerial != serial) {
				return;
			}
			ExoPlayer player = ensurePlayer();
			if (videoContainer != null) {
				videoContainer.setVisibility(View.VISIBLE);
			}
			if (videoSurface != null) {
				videoSurface.setVisibility(View.VISIBLE);
				player.setVideoSurfaceView(videoSurface);
			}
			getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

			bufferingStartedAtMs = SystemClock.elapsedRealtime();
			ensureMediaSourceFactories();

			MediaSource videoSource = videoSourceFactory.createMediaSource(MediaItem.fromUri(Uri.parse(videoUrl)));
			MediaSource finalSource;
			if (audioUrl != null && !audioUrl.isEmpty()) {
				MediaSource audioSource = audioSourceFactory.createMediaSource(MediaItem.fromUri(Uri.parse(audioUrl)));
				finalSource = new MergingMediaSource(true, videoSource, audioSource);
			} else {
				finalSource = videoSource;
			}

			player.setMediaSource(finalSource, Math.max(0L, positionMs));
			player.setPlaybackParameters(new PlaybackParameters(rate > 0f ? rate : 1.0f));
			player.setPlayWhenReady(!startPaused);
			player.prepare();

			mainHandler.removeCallbacks(pollRunnable);
			mainHandler.postDelayed(pollRunnable, 100);
		});
	}

	public void playerStop() {
		snapFlags = 0L;
		mainHandler.post(() -> {
			mainHandler.removeCallbacks(pollRunnable);
			restoreDisplayMode();
			if (exoPlayer != null) {
				exoPlayer.stop();
				exoPlayer.clearMediaItems();
				if (videoSurface != null) {
					exoPlayer.clearVideoSurfaceView(videoSurface);
				}
			}
			if (videoSurface != null) {
				// Destroying the SurfaceView's Surface wipes the last frame so it cannot flash on the next video.
				videoSurface.setVisibility(View.GONE);
			}
			if (videoContainer != null) {
				videoContainer.setVisibility(View.GONE);
			}
			getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
		});
	}

	public void playerSetPaused(final boolean paused) {
		mainHandler.post(() -> {
			if (exoPlayer != null) {
				exoPlayer.setPlayWhenReady(!paused);
			}
		});
	}

	public void playerSetRate(final float rate) {
		mainHandler.post(() -> {
			if (exoPlayer != null && rate > 0f) {
				exoPlayer.setPlaybackParameters(new PlaybackParameters(rate));
			}
		});
	}

	public void playerSeek(final long positionMs) {
		snapPositionMs = Math.max(0L, positionMs);
		mainHandler.post(() -> {
			if (exoPlayer != null) {
				exoPlayer.seekTo(Math.max(0L, positionMs));
			}
		});
	}

	public void playerPoll(long[] out) {
		if (out == null || out.length < 7) {
			return;
		}
		out[0] = snapFlags;
		out[1] = snapPositionMs;
		out[2] = snapDurationMs;
		out[3] = snapBufferedMs;
		out[4] = snapWidth;
		out[5] = snapHeight;
		out[6] = snapSerial;
	}
}
