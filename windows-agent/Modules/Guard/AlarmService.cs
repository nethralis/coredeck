using NAudio.Wave;

namespace CoreDeck.Agent.Modules.Guard;

/// <summary>
/// Generates a clean two-tone alert siren via NAudio with a 30-second auto-stop safety cap.
/// Zero audio handles held when idle.
/// </summary>
public sealed class AlarmService : IDisposable
{
    private readonly object _gate = new();
    private WaveOutEvent? _waveOut;
    private CancellationTokenSource? _autoStopCts;
    private bool _disposed;

    public bool IsRinging
    {
        get
        {
            lock (_gate) return _waveOut is not null;
        }
    }

    public bool Start(int maxDurationSeconds = 30)
    {
        lock (_gate)
        {
            if (_disposed) return false;
            StopLocked();

            try
            {
                var provider = new SirenWaveProvider();
                var waveOut = new WaveOutEvent();
                waveOut.Init(provider);
                waveOut.Play();

                _waveOut = waveOut;
                _autoStopCts = new CancellationTokenSource();
                var token = _autoStopCts.Token;
                var duration = Math.Clamp(maxDurationSeconds, 5, 60);

                _ = Task.Run(async () =>
                {
                    try
                    {
                        await Task.Delay(TimeSpan.FromSeconds(duration), token);
                        Stop();
                    }
                    catch (OperationCanceledException)
                    {
                        // Stopped manually.
                    }
                }, token);

                return true;
            }
            catch
            {
                StopLocked();
                return false;
            }
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            StopLocked();
        }
    }

    private void StopLocked()
    {
        if (_autoStopCts is not null)
        {
            try { _autoStopCts.Cancel(); } catch { }
            _autoStopCts.Dispose();
            _autoStopCts = null;
        }

        if (_waveOut is not null)
        {
            try { _waveOut.Stop(); } catch { }
            try { _waveOut.Dispose(); } catch { }
            _waveOut = null;
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Stop();
    }

    private sealed class SirenWaveProvider : WaveProvider32
    {
        private int _sampleIndex;

        public SirenWaveProvider() : base(44100, 1) { }

        public override int Read(float[] buffer, int offset, int sampleCount)
        {
            const double sr = 44100.0;
            for (int n = 0; n < sampleCount; n++)
            {
                double t = _sampleIndex++ / sr;
                // Alternate between 880 Hz and 1175 Hz every 0.35 seconds
                double freq = ((int)(t / 0.35) % 2 == 0) ? 880.0 : 1175.0;
                buffer[offset + n] = (float)(0.45 * Math.Sin(2.0 * Math.PI * freq * t));
            }
            return sampleCount;
        }
    }
}
