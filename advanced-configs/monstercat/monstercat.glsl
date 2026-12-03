#include "linear/structs.glsl"
#include "utils/post-processing/glow/structs.glsl"

// =====================================================================================
// Monstercat-style spectrum (2013-2017 YouTube visualiser look)
//
//  * 63 bars, 20 Hz - 16 kHz (log, slightly bass-weighted), bass on the left - fitted to a real 2014 upload
//      (bar count / range from marcopixel's Rainmeter recreation: BarCount=63, FreqMin=20, FreqMax=16000)
//  * "monstercat" neighbour filter from cava: every bar is at least neighbour / 1.5^distance,
//      which gives the characteristic smooth mounds that rise and fall with the bass
//  * flat rectangular bars, 67% of each slot (measured on a real 2014 frame)
//  * official Monstercat genre colours, each held, then faded to the next
//
// Needs its own audio stream in config.yaml (audio3: sample-rate 32000, fragment-size 8192,
// fft-scale 0, fft-cutOff 0). If you change sample-rate there, change MC_SAMPLE_RATE here.
// Previous version: monstercat.glsl.bak-2026-12-03
// =====================================================================================

#define coordinateRotation 0

#define MC_BARS 63.0
#define MC_SAMPLE_RATE 32000.0
#define MC_FREQ_MIN 20.0     // fitted to a real 2014 Monstercat video: the short left bars are quiet sub-bass
#define MC_FREQ_MAX 16000.0  // top of the 32 kHz stream
#define MC_FREQ_WARP 1.10    // >1 gives more bars to the bass (fitted: 1.1)

// Level shaping, calibrated on real music with this stream's FFT output (log(mag + 1) / 3):
// noise floor ~0.35, loud peaks ~1.9. Needs `float-textures: true` on the stream (GL_R16 would clip at 1.0).
#define MC_FLOOR 0.15
#define MC_RANGE 0.80
#define MC_TILT 0.06          // per octave around 1 kHz: fitted so bar heights match a real 2014 Monstercat upload
#define MC_CURVE 1.50         // <1 lifts mid-level bars and compresses peaks; >1 = punchier (fitted: 1.0)
#define MC_MIN_LEVEL 0.06     // bars never fully vanish (classic Monstercat bars always keep some height)

// Bar scale vs headroom (both as fractions of window height):
//   MC_BAR_SCALE   = height of a level-1.0 bar. Raise to make all bars bigger.
//   MC_MAX_LEVEL   = ceiling; loud moments can exceed 1.0 up to this before hitting the top.
//   (MC_BAR_SCALE * MC_MAX_LEVEL + MC_PANEL_PAD must stay below ~0.95.)
#define MC_BAR_SCALE 0.85
#define MC_MAX_LEVEL 1.12

// cava monstercat filter: neighbour influence falls off by 1.5x per bar
#define MC_FALLOFF 1.20        // fitted to the real video (cava uses 1.5): wide, smooth mounds
#define MC_SPREAD 8           // 1.2^8 = 4.3x weaker at the edge of the spread

// Slot width in pixels so the window always holds ~63 bars, whatever its size / scaling
#define fragmentWidth max(int(r_resolution.x / MC_BARS), 3)
#define leftPadding 0
#define rightPadding 0

// Upward only, bars only
#define visualiserDirections 0
#define visualiserMode 1

// Official Monstercat genre colours (as listed by marcopixel's Monstercat-Visualizer:
// wiki "Dynamic Coloring" + @Resources/variables.ini). Order chosen so neighbours blend nicely.
const int MC_COLOR_COUNT = 12;
const vec4 MC_COLORS[12] = vec4[12](
    vec4(230., 206.,   0., 255.) / 255.,  // Electro         #E6CE00
    vec4(234., 140.,   6., 255.) / 255.,  // House           #EA8C06
    vec4(242.,  25.,   4., 255.) / 255.,  // Drum & Bass     #F21904
    vec4(140.,  15.,  39., 255.) / 255.,  // Trap            #8C0F27
    vec4(243.,  33., 136., 255.) / 255.,  // Drumstep        #F32188
    vec4(141.,   4., 225., 255.) / 255.,  // Dubstep         #8D04E1
    vec4(154., 152., 252., 255.) / 255.,  // Future Bass     #9A98FC
    vec4(  0., 126., 231., 255.) / 255.,  // Trance          #007EE7
    vec4( 28., 171., 179., 255.) / 255.,  // Nu Disco/Indie  #1CABB3
    vec4( 11., 151.,  87., 255.) / 255.,  // Glitch Hop      #0B9757
    vec4(  1., 151.,   0., 255.) / 255.,  // Hard Dance      #019700
    vec4(193., 193., 193., 255.) / 255.   // EDM/Electronic  #C1C1C1
);

// Colour timing: time * MC_CYCLE_SPEED advances one colour per 1.0 (0.002 ~ 10 s, as before).
// Each colour is held for (1 - MC_FADE) of its slot, then fades into the next.
const float MC_CYCLE_SPEED = 0.002;
const float MC_FADE = 0.25;

// ---- spectrum helpers ---------------------------------------------------------------

// Raw level of bar k (0..N-1): loudest of 2 samples across the bar's frequency band,
// both channels averaged. The FFT texture covers 0..sample-rate, so x = f / sample-rate.
float mcBandLevel(float k, float N)
{
    float ratio = MC_FREQ_MAX / MC_FREQ_MIN;
    float x0 = MC_FREQ_MIN * pow(ratio, pow(k / N, MC_FREQ_WARP)) / MC_SAMPLE_RATE;
    float x1 = MC_FREQ_MIN * pow(ratio, pow((k + 1.) / N, MC_FREQ_WARP)) / MC_SAMPLE_RATE;

    float level = 0.;
    for (int s = 0; s < 2; s++)
    {
        float x = mix(x0, x1, (float(s) + .5) / 2.);
        level = max(level, .5 * (texture(audioL, x).x + texture(audioR, x).x));
    }

    float centreHz = sqrt(x0 * x1) * MC_SAMPLE_RATE;
    level += MC_TILT * log2(centreHz / 1000.);   // spectral tilt around 1 kHz (fitted on the real video)
    level = max((level - MC_FLOOR) / MC_RANGE, 0.);
    return clamp(pow(level, MC_CURVE), MC_MIN_LEVEL, MC_MAX_LEVEL);
}

// Per-pixel cache: the linear shader asks for the same bar more than once per pixel.
float mcCachedN = -1.;
float mcCachedLevel = 0.;

void init()
{
    audioSettings.mode = 1;
    audioSettings.combineChannels = 1;

    // Level 1.0 = MC_BAR_SCALE of the window height (bars start MC_PANEL_PAD above the panel's bottom edge)
    bar.audio.multiplier = MC_BAR_SCALE * r_resolution.y;

    // No merging - individual bars like Monstercat
    bar.mergeLeftBar = 0;
    bar.mergeRightBar = 0;
}

// Replaces the default linear sample with: log-spaced band level + cava monstercat filter.
void audioFetch(inout float fetchedAudio, float n, float lastN)
{
    // Only this pixel's own bar is used (no merging / connectors), skip neighbours' requests.
    if (abs(n - bar.fragment.n) > .5)
    {
        fetchedAudio = 0.;
        return;
    }
    if (n == mcCachedN)
    {
        fetchedAudio = mcCachedLevel;
        return;
    }

    float N = lastN + 1.;

    // 1) raw levels for this bar and its neighbours (computed once each)
    float raw[2 * MC_SPREAD + 3];
    for (int i = 0; i < 2 * MC_SPREAD + 3; i++)
    {
        float j = n + float(i - MC_SPREAD - 1);
        raw[i] = (j < 0. || j > lastN) ? 0. : mcBandLevel(j, N);
    }

    // 2) light blur across neighbouring bars (1/4, 1/2, 1/4), like the original's smooth slopes,
    //    then 3) the monstercat filter: each bar is at least neighbour / MC_FALLOFF^distance
    float level = 0.;
    for (int d = -MC_SPREAD; d <= MC_SPREAD; d++)
    {
        int i = d + MC_SPREAD + 1;
        float j = n + float(d);
        if (j < 0. || j > lastN)
            continue;
        float smoothed = .25 * raw[i - 1] + .5 * raw[i] + .25 * raw[i + 1];
        level = max(level, smoothed / pow(MC_FALLOFF, abs(float(d))));
    }

    mcCachedN = n;
    mcCachedLevel = level;
    fetchedAudio = level;
}

void setOffsets(float direction, inout vec2 particleOffset, inout vec2 barOffset, inout vec2 barSizeOffset, vec2 barAudio, vec2 particleAudio, float xCoordinate, float n, float lastN)
{
}

vec4 getCycleColor(float t)
{
    float phase = mod(t, float(MC_COLOR_COUNT));
    int i = int(floor(phase));
    int next = (i + 1) % MC_COLOR_COUNT;
    float blend = smoothstep(1. - MC_FADE, 1., fract(phase));
    return mix(MC_COLORS[i], MC_COLORS[next], blend);
}

// Dark rounded panel behind the bars, for contrast against any wallpaper/window.
#define MC_PANEL_COLOR vec3(0.02, 0.02, 0.035)
#define MC_PANEL_OPACITY 0.70
#define MC_PANEL_RADIUS 0.07   // corner radius, fraction of window height
#define MC_PANEL_PAD 0.04      // gap between panel bottom edge and bar bases, fraction of height

float mcPanelAlpha()
{
    // bar.fragment.coords = this pixel (r_gl_FragCoord isn't declared in the vertex shader, which also includes this file)
    vec2 p = bar.fragment.coords - r_resolution.xy * .5;
    float radius = MC_PANEL_RADIUS * r_resolution.y;
    vec2 q = abs(p) - (r_resolution.xy * .5 - 1.) + radius;
    float dist = length(max(q, 0.)) + min(max(q.x, q.y), 0.) - radius;
    return 1. - smoothstep(-1.5, 0., dist);
}

void setProps()
{
    // Flat rectangular bars
    bar.type = 0;

    // height_up (minimum bar), width (67% of the slot, measured on a real 2014 frame: 11 px bars / 16.5 px pitch), height_down
    bar.size = vec3(3.0, .67 * float(fragmentWidth), 0.0);
    bar.borderSize = vec3(0.0, 0.0, 0.0);

    // Bars grow up from just above the bottom of the panel
    bar.offset.y = -r_resolution.y / 2.0 + MC_PANEL_PAD * r_resolution.y;

    // Translucent dark panel behind everything
    bar.bgColor = vec4(MC_PANEL_COLOR, MC_PANEL_OPACITY * mcPanelAlpha());

    // Crisp edges
    bar.innerSoftness = vec3(1.0, 1.0, 0.0);
    bar.outerSoftness = vec3(1.0, 1.0, 0.0);

    vec4 currentColor = getCycleColor(time * MC_CYCLE_SPEED);
    bar.color = currentColor;
    bar.borderColor = currentColor;
}

void setParticleDownProps()
{
}

void modifySDFs()
{
}

void setGlow0(inout Glow glow)
{
    glow.intensity = 0.0;
    glow.size = 0;
}
