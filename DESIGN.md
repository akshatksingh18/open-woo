# Open-Woo design system

The app's visual contract, implemented in `lib/ui2/theme.dart` (tokens), `grammar.dart` and
`charts.dart`. [lib/ui2/README.md](lib/ui2/README.md) explains the components and the rules the
tests enforce.

## Direction

Earth Pigment Studio on a deep kraft ground. Each metric family owns one flat earth/jewel
colour. All of a screen's data sits on cream panels above the kraft. Two behaviours matter everywhere:
- **Honest gaps**: every missing day is a hatched blank.
- **Freshness**: an amber "NEW" marker stays on until the value has been
  seen, and unavailable values show in amber with "—".

Light appearance only.

## Colour Tokens

| Token | Hex | Use |
|---|---|---|
| ground | `#C9AE84` | screen background (deep kraft) |
| paper | `#F4EBDA` | data panels, tab bar |
| ink | `#2A211B` | primary text and numbers |
| ink2 | `#3A2F27` | labels and secondary text |
| onGround | `#3B2F23` | text placed directly on the kraft |
| rule | `#E2D2B8` | 1 px dividers inside panels |
| recovery | `#2E7D63` | recovery, HRV, resting HR, active tab |
| sleep | `#34478F` | sleep, deep stage, breathing |
| strain | `#C24E25` | strain, runs, live workout |
| food | `#A8730A` | calories and macros |
| body | `#7A4F30` | steps, weight, body |
| alert | `#C8551B` | NEW marker, unavailable and stale values only |
| hatch | `#CDBBA2` | missing-day hatching |

Each family colour is used only for its own data. Alert colour never decorates.

## Type And Size

- **Typeface:** the system face (SF Pro), with Dynamic Type respected.
- **Food card:** a ring with calories left (or explicit overage), eaten and the fixed goal beside it, then four
  slim macro value/target rows with protein larger. The arc is the known remaining fraction;
  absent or partial balances do not imply an exact arc. Amount bounds remain explicit. Unknown macro tracks are hatched
  and say not logged, not zero. All macros stay visible; large text stacks the ring and summary.
  Add food follows; full meal, counting, calendar and maintenance flows remain.
- **Hero number:** one primary number per card, 64 pt or 48 pt for long values in the shared
  HeroStat. Display-number scaling is bounded to keep a stable headline; supporting body,
  labels, units and actions retain full Dynamic Type. Long values scroll horizontally intact.
- **Row values:** 24 pt semibold in MetricLine, with units and qualified context below;
  tabular figures. Normal rows share a right edge independent of a chart or chevron.
- **Labels:** metric labels use sentence case and body size. Small section markers retain
  the existing uppercase style. Supporting text uses the existing medium-weight floor.
- **Large text:** rows reflow to full-width labels and intact values; comparison groups stack.
  Detail titles use their own full-width line. No metric ellipsis, digit wrapping or FittedBox
  shrinking in the shared metric/comparison primitives; vertical scrolling is expected.

## Shape And Layout

- **Panels:** 26 pt continuous corners, 12 pt side margin and a soft shadow.
- **Rows:** flexible label, optional real-history mini chart, right-anchored value, and a
  stable action gutter. Units sit under the value. Charts have no empty placeholder slot.
- **Composition:** Today leads with Recovery and early daily actions, with unique totals shown
  once. Trends groups recovery/sleep, heart/breathing and activity/wear, retaining pins and
  input gates. Train leads with Start/Resume and history before long chart material. Progress
  keeps one fixed-week goal judgment; exploration periods cannot change it. Reasoning and
  all detailed evidence remain reachable.
- **Illustration:** subtle authored leaf and moon artwork adds visual relief without
  implying data. It is excluded from accessibility semantics and may hide at large text.
  Charts, missing-data hatching and real photos retain their actual meaning.
- **Charts:**
  - Today and details use 7-day tiles.
  - Trends at 7 days uses bar charts.
  - Trends at 30 days uses a thin daily line plus a bold 7-day average line.
  - Trends at 3 months uses weekly-average points with a soft low-high band.
  - Missing data breaks the line and shows a hatched gap; a line never bridges a gap.
  - Target bars require a real target. Recomposition has no invented percentage or endpoint.
- **Navigation:** the system tab bar (Today, Trends, Food, Train, Progress); standard
  back navigation; segmented controls for ranges.
- **Estimates and absence:** estimates are labelled ("estimate"). Absent values are "—" with
  a one-line reason.
