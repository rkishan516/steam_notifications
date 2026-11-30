/// Corner style of the notification stack window.
///
/// Windows 11 draws the corners, with a matching border and shadow, so they
/// stay smooth without the window needing transparency. Other platforms
/// and Windows 10 keep square corners.
enum StackCorners {
  /// Square corners.
  square,

  /// The system's standard window radius (8px at 100% scale).
  round,

  /// The system's small radius (4px at 100% scale), as used by menus.
  roundSmall,
}
