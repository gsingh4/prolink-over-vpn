using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Media;
using Brush = System.Windows.Media.Brush;
using Brushes = System.Windows.Media.Brushes;
using Pen = System.Windows.Media.Pen;
using Point = System.Windows.Point;

namespace ProLink;

sealed class LinkChart : FrameworkElement
{
    const double MarginX = 70, Top = 10, Bottom = 63;
    static readonly Typeface Face = new("Segoe UI");
    LinkStep?[] steps = new LinkStep?[LinkHistory.Count];
    Point? pointer;

    public LinkChart()
    {
        MouseMove += (_, e) => { pointer = e.GetPosition(this); InvalidateVisual(); };
        MouseLeave += (_, _) => { pointer = null; InvalidateVisual(); };
    }

    public void Show(LinkStep?[] values, LinkStep? latest)
    {
        steps = values;
        var worst = Health.Good;
        int drops = 0;
        bool down = false;
        foreach (var step in steps)
        {
            if (step?.Quality > worst) worst = step.Quality;
            if (!down && step?.Dropped == true) drops++;
            down = step?.Dropped == true;
        }
        var current = latest == null ? "" : $"Now {latest.Quality}, {latest.Details}. ";
        AutomationProperties.SetHelpText(this, $"{current}Worst over five minutes {worst}. {drops} dropouts.");
        InvalidateVisual();
    }

    static double Scale(double value)
    {
        double unit = Math.Pow(10, Math.Floor(Math.Log10(value)));
        return unit * (value <= unit ? 1 : value <= unit * 2 ? 2 : value <= unit * 5 ? 5 : 10);
    }

    protected override void OnRender(DrawingContext dc)
    {
        double width = ActualWidth, right = width - MarginX;
        if (right <= MarginX) return;
        dc.DrawRectangle(Brushes.Transparent, null, new Rect(RenderSize));
        Brush Ink(string key) => (Brush)FindResource(key);
        Brush ColorOf(Health health) => Ink("Chart" + health);
        var grid = new Pen(Ink("Edge"), 1);
        double dx = (right - MarginX) / steps.Length;
        double X(int i) => MarginX + i * dx;
        FormattedText Text(string content, string color = "Muted") =>
            new(content, CultureInfo.CurrentCulture, System.Windows.FlowDirection.LeftToRight,
                Face, 11, Ink(color), VisualTreeHelper.GetDpi(this).PixelsPerDip);
        void Label(string value, bool left, double y)
        {
            var label = Text(value);
            dc.DrawText(label, new(left ? MarginX - label.Width - 7 : right + 7, y - label.Height / 2));
        }
        double speed = Scale(Math.Max(500000, steps.Max(s => s?.Speed) ?? 0));
        double delay = Scale(Math.Max(100, steps.Max(s => s?.Delay) ?? 0));
        Label($"{delay:0} ms", true, Top);
        Label("Delay", true, (Top + Bottom) / 2);
        Label(LinkStep.Rate((long)speed), false, Top);
        Label("Speed", false, (Top + Bottom) / 2);
        foreach (double y in new[] { Top, Bottom }) dc.DrawLine(grid, new(MarginX, y), new(right, y));
        for (int i = 0; i < steps.Length; i++)
        {
            if (steps[i] is not LinkStep step) continue;
            var brush = ColorOf(step.Quality);
            if (step.Dropped)
            {
                dc.PushOpacity(.21);
                dc.DrawRectangle(brush, null, new(X(i), Top, dx, Bottom - Top));
                dc.Pop();
            }
            double h = 2 + 2 * (int)step.Quality;
            dc.DrawRectangle(brush, null, new(X(i), Bottom + 11 - h, dx + .4, h));
        }

        // Start a new path at every missing value, including a dropout inside a bucket.
        void Plot(bool latency)
        {
            int i = 0;
            long? Value(int index) => latency ? steps[index]?.Delay : steps[index]?.Speed;
            Point At(int index) => new(X(index) + dx / 2, Bottom - (Bottom - Top) * Value(index)!.Value / (latency ? delay : speed));
            Health Segment(int index) => latency ? Health.Good :
                (Health)Math.Max((int)steps[index]!.Quality, (int)steps[index + 1]!.Quality);
            while (i < steps.Length)
            {
                if (Value(i) == null) { i++; continue; }
                int start = i;
                while (i + 1 < steps.Length && Value(i + 1) != null) i++;
                int end = i++;
                if (start == end)
                    dc.DrawEllipse(latency ? Ink("ChartDelay") : ColorOf(steps[start]!.Quality), null, At(start), 1.3, 1.3);
                while (start < end)
                {
                    var health = Segment(start);
                    int last = start + 1;
                    while (last < end && Segment(last) == health) last++;
                    Brush brush = latency ? Ink("ChartDelay") : ColorOf(health);
                    var pen = new Pen(brush, 1.6) { LineJoin = PenLineJoin.Round };
                    if (latency) pen.DashStyle = new DashStyle([2, 1.4], 0);
                    var path = new StreamGeometry();
                    using (var g = path.Open())
                    {
                        g.BeginFigure(At(start), !latency, false);
                        for (int n = start + 1; n <= last; n++) g.LineTo(At(n), true, false);
                        if (!latency)
                        {
                            g.LineTo(new(At(last).X, Bottom), false, false);
                            g.LineTo(new(At(start).X, Bottom), false, false);
                        }
                    }
                    if (!latency)
                    {
                        dc.PushOpacity(.16);
                        dc.DrawGeometry(brush, null, path);
                        dc.Pop();
                    }
                    dc.DrawGeometry(null, pen, path);
                    start = last;
                }
            }
        }
        Plot(false);
        Plot(true);
        if (pointer is not Point p || p.X < MarginX || p.X >= right) return;
        int index = Math.Min(steps.Length - 1, (int)((p.X - MarginX) / dx));
        if (steps[index] is not LinkStep sample) return;
        dc.DrawLine(new(Ink("Muted"), 1), new(p.X, Top), new(p.X, Bottom + 11));
        var time = Text(sample.Time.ToLocalTime().ToString("T"));
        var details = Text(sample.Details, "Ink");
        double w = Math.Max(time.Width, details.Width) + 18;
        double x = Math.Clamp(p.X < width / 2 ? p.X + 10 : p.X - w - 10, 0, Math.Max(0, width - w));
        double yTip = Math.Clamp(p.Y - 21, 0, Math.Max(0, ActualHeight - 42));
        dc.DrawRoundedRectangle(Ink("Page"), grid, new(x, yTip, w, 42), 6, 6);
        dc.DrawText(time, new(x + 9, yTip + 4));
        dc.DrawText(details, new(x + 9, yTip + 20));
    }
}
