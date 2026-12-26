//! The screenshot editor without any drawing or windows: selection, tools, annotations and undo.
//! Coordinates are points of one display, with y pointing down.
use minimalad_config::ToolChoices;
use minimalad_core::{Edges, PixelRect, UndoHistory, K};

pub type Point = (f64, f64);

pub const RED: u32 = 0xF5222D;
const YELLOW: u32 = 0xFFD600;
const DARK: u32 = 0x1F1F1F;
/// Colors that are always offered. A picked color is added at the end.
const PALETTE: [u32; 8] = [RED, 0xFA8C16, YELLOW, 0x2FB344, 0x1A82FF, 0x8E44EC, DARK, 0xFFFFFF];
/// Selections smaller than this on both sides are accidents.
const MIN_SELECTION: i32 = 3;

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Tool {
    #[default]
    None,
    Shape,
    Line,
    Pencil,
    Marker,
    Mosaic,
    Text,
    Eraser,
    ColorPicker,
}

impl Tool {
    const ALL: [Self; 9] = [
        Self::None,
        Self::Shape,
        Self::Line,
        Self::Pencil,
        Self::Marker,
        Self::Mosaic,
        Self::Text,
        Self::Eraser,
        Self::ColorPicker,
    ];

    /// Key in the saved choices.
    fn name(self) -> &'static str {
        ["None", "Shape", "Line", "Pencil", "Marker", "Mosaic", "Text", "Eraser", "ColorPicker"][self as usize]
    }

    fn default_color(self) -> u32 {
        match self {
            Self::Marker => YELLOW,
            Self::Mosaic => DARK,
            _ => RED,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum LineKind {
    Arrow,
    Straight,
    Polyline,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Redaction {
    Brush,
    Rectangle,
    Ellipse,
    Blackout,
    Blur,
    SolidRectangle,
    SolidEllipse,
}

impl Redaction {
    const ALL: [Self; 7] = [
        Self::Brush,
        Self::Rectangle,
        Self::Ellipse,
        Self::Blackout,
        Self::Blur,
        Self::SolidRectangle,
        Self::SolidEllipse,
    ];

    fn uses_strength(self) -> bool {
        matches!(self, Self::Brush | Self::Rectangle | Self::Ellipse | Self::Blur)
    }

    fn uses_color(self) -> bool {
        matches!(self, Self::SolidRectangle | Self::SolidEllipse)
    }

    fn snaps_to_square(self) -> bool {
        !matches!(self, Self::Brush | Self::Blackout | Self::Blur)
    }

    pub fn is_ellipse(self) -> bool {
        matches!(self, Self::Ellipse | Self::SolidEllipse)
    }
}

#[derive(Clone, PartialEq, Debug)]
pub enum Kind {
    Rectangle,
    Ellipse,
    Line,
    Arrow,
    Pencil,
    Marker,
    Eraser,
    Redact {
        mode: Redaction,
        strength: u8,
    },
    /// `width` is the font size, and the only point is the top left corner.
    Text(String),
}

/// One annotation. It never changes after it was added, so undo only has to move it.
#[derive(Clone, PartialEq, Debug)]
pub struct Mark {
    pub kind: Kind,
    pub points: Vec<Point>,
    pub width: f64,
    /// `RRGGBB`
    pub color: u32,
}

impl Mark {
    /// Smallest rectangle around the points, as x, y, width and height.
    pub fn bounds(&self) -> (f64, f64, f64, f64) {
        let start = (f64::MAX, f64::MAX, f64::MIN, f64::MIN);
        let (l, t, r, b) =
            self.points.iter().fold(start, |a, p| (a.0.min(p.0), a.1.min(p.1), a.2.max(p.0), a.3.max(p.1)));
        (l, t, r - l, b - t)
    }

    /// Parts of an arrow: its shaft and the triangle of its head.
    pub fn arrow(&self) -> (Vec<Point>, Option<[Point; 3]>) {
        let tip = *self.points.last().expect("a line has points");
        let far = |p: &Point| (tip.0 - p.0).hypot(tip.1 - p.1) >= 1.0;
        let Some(i) = self.points[..self.points.len() - 1].iter().rposition(far) else {
            return (self.points.clone(), None);
        };
        let from = self.points[i];
        let (dx, dy) = (tip.0 - from.0, tip.1 - from.1);
        let length = dx.hypot(dy);
        let head = (self.width * 2.5 + 8.0).min(length);
        let (ux, uy) = (dx / length, dy / length);
        let back = |by: f64| (tip.0 - ux * by, tip.1 - uy * by);
        let (base, half) = (back(head), head * 0.5);
        let mut shaft = self.points[..=i].to_vec();
        shaft.push(back(head * 0.8));
        let wing = |side: f64| (base.0 - uy * half * side, base.1 + ux * half * side);
        (shaft, Some([tip, wing(1.0), wing(-1.0)]))
    }
}

#[derive(Clone, Copy, PartialEq, Debug, Default)]
enum Drag {
    #[default]
    None,
    Select,
    Move,
    Resize(Edges),
    Draw,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Cursor {
    Arrow,
    Cross,
    Hand,
    Text,
    LeftRight,
    UpDown,
}

/// What a button of the toolbar does.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Command {
    Tool(Tool),
    Ellipse(bool),
    Line(LineKind),
    Redaction(Redaction),
    Strength(u8),
    Size(u8),
    Color(usize),
    Undo,
    Redo,
    Copy,
    Save,
    Pin,
    Ocr,
    Scroll,
    Close,
}

/// What the owner of the editor has to do.
#[derive(Clone, PartialEq, Debug)]
pub enum Request {
    /// A selection began here, so other displays drop theirs.
    SelectionStarted,
    /// Show a text field. Its text comes back through [`Editor::add_text`].
    EditText {
        at: Point,
        size: f64,
        color: u32,
    },
    /// Read the color at this point and hand it to [`Editor::picked`].
    PickColor(Point),
    /// The choices of tools changed and should be saved.
    ChoicesChanged,
    Copy,
    Save,
    Pin,
    Ocr,
    Scroll,
    Close,
}

pub enum Item {
    Button {
        symbol: &'static str,
        tip: K,
        command: Command,
        on: bool,
        enabled: bool,
        primary: bool,
    },
    /// A round sample: of a size, or of a color.
    Dot {
        diameter: f64,
        color: u32,
        tip: Option<K>,
        command: Command,
        on: bool,
    },
    Separator,
}

pub struct Editor {
    pub bounds: PixelRect,
    pub selection: PixelRect,
    pub tool: Tool,
    pub cursor: Option<Point>,
    /// The point whose color was copied last.
    pub copied: Option<Point>,
    pub choices: ToolChoices,
    /// Windows on this display from front to back. A click selects the one under the pointer.
    pub windows: Vec<PixelRect>,
    /// A window that was selected for the user. The first drag replaces it instead of moving it.
    suggested: PixelRect,
    history: UndoHistory<Mark>,
    drag: Drag,
    drag_from: Point,
    before_drag: PixelRect,
    points: Vec<Point>,
    drawing_polyline: bool,
    palette: Vec<u32>,
    styles: [(u32, u8); 9],
}

impl Editor {
    pub fn new(width: i32, height: i32, mut choices: ToolChoices, suggested: Option<PixelRect>) -> Self {
        choices.normalize();
        let mut palette = PALETTE.to_vec();
        let styles = Tool::ALL.map(|tool| {
            let size = choices.sizes.get(tool.name()).map_or(1, |s| *s as u8);
            let saved = choices.colors.get(tool.name()).and_then(|c| u32::from_str_radix(&c[1..], 16).ok());
            if let Some(c) = saved.filter(|c| palette.len() == PALETTE.len() && !palette.contains(c)) {
                palette.push(c);
            }
            (saved.unwrap_or(tool.default_color()), size)
        });
        let suggested = suggested.filter(|s| s.w >= 24 && s.h >= 24).unwrap_or_default();
        Self {
            bounds: PixelRect::new(0, 0, width, height),
            selection: suggested,
            suggested,
            tool: Tool::None,
            cursor: None,
            copied: None,
            choices,
            windows: Vec::new(),
            history: UndoHistory::default(),
            drag: Drag::None,
            drag_from: (0.0, 0.0),
            before_drag: PixelRect::default(),
            points: Vec::new(),
            drawing_polyline: false,
            palette,
            styles,
        }
    }

    pub fn marks(&self) -> &[Mark] {
        self.history.items()
    }

    fn color(&self) -> u32 {
        self.styles[self.tool as usize].0
    }

    fn size(&self) -> usize {
        usize::from(self.styles[self.tool as usize].1.min(2))
    }

    fn ellipse(&self) -> bool {
        self.choices.shape_kind == Some(1)
    }

    fn line_kind(&self) -> LineKind {
        [LineKind::Arrow, LineKind::Straight, LineKind::Polyline][self.choices.line_kind.unwrap_or(0) as usize]
    }

    fn redaction(&self) -> Redaction {
        Redaction::ALL[self.choices.mosaic_kind.unwrap_or(0) as usize]
    }

    fn strength(&self) -> u8 {
        self.choices.mosaic_strength.unwrap_or(1) as u8
    }

    pub fn stroke_width(&self) -> f64 {
        let base = [2.0, 4.0, 8.0][self.size()];
        match self.tool {
            Tool::Marker => base * 4.0,
            Tool::Mosaic | Tool::Eraser => base * 6.0,
            _ => base,
        }
    }

    pub fn text_size(&self) -> f64 {
        [16.0, 24.0, 40.0][usize::from(self.styles[Tool::Text as usize].1.min(2))]
    }

    fn is_suggested(&self) -> bool {
        !self.selection.is_empty() && self.selection == self.suggested
    }

    /// Whether dragging draws from one corner or end to the other, instead of along the path.
    fn drags_area(&self) -> bool {
        match self.tool {
            Tool::Shape | Tool::Line => true,
            Tool::Mosaic => self.redaction() != Redaction::Brush,
            _ => false,
        }
    }

    /// The annotation that is being drawn.
    pub fn preview(&self) -> Option<Mark> {
        let enough = self.points.len() >= if self.drags_area() { 2 } else { 1 };
        let kind = match self.tool {
            _ if !enough => return None,
            Tool::Shape if self.ellipse() => Kind::Ellipse,
            Tool::Shape => Kind::Rectangle,
            Tool::Line if self.line_kind() == LineKind::Straight => Kind::Line,
            Tool::Line => Kind::Arrow,
            Tool::Pencil => Kind::Pencil,
            Tool::Marker => Kind::Marker,
            Tool::Eraser => Kind::Eraser,
            Tool::Mosaic => Kind::Redact { mode: self.redaction(), strength: self.strength() },
            _ => return None,
        };
        Some(Mark { kind, points: self.points.clone(), width: self.stroke_width(), color: self.color() })
    }

    /// The window that a click would select.
    pub fn window_under_pointer(&self) -> Option<PixelRect> {
        let free = self.selection.is_empty() && self.drag == Drag::None && self.tool == Tool::None;
        let (x, y) = self.cursor.filter(|_| free)?;
        self.windows.iter().find(|w| w.contains(x, y)).map(|w| w.intersect(self.bounds)).filter(|w| w.w >= 24)
    }

    fn edges_at(&self, (x, y): Point) -> Edges {
        const REACH: f64 = 6.0;
        let s = self.selection;
        if s.is_empty() || !s.inflate(REACH as i32).contains(x, y) {
            return Edges::default();
        }
        let near = |a: f64, b: i32| (a - f64::from(b)).abs() <= REACH;
        let pick = |high, low, is_high, is_low| {
            if is_high {
                high
            } else if is_low {
                low
            } else {
                Edges::default()
            }
        };
        pick(Edges::RIGHT, Edges::LEFT, near(x, s.right()), near(x, s.x))
            | pick(Edges::BOTTOM, Edges::TOP, near(y, s.bottom()), near(y, s.y))
    }

    pub fn is_idle(&self) -> bool {
        self.drag == Drag::None
    }

    /// The toolbar hides while the selection changes, but not while drawing.
    pub fn shows_toolbar(&self) -> bool {
        !self.selection.is_empty() && matches!(self.drag, Drag::None | Drag::Draw)
    }

    pub fn cursor_shape(&self, p: Point) -> Cursor {
        if self.tool == Tool::ColorPicker {
            return Cursor::Cross;
        }
        let edges = match self.drag {
            Drag::Resize(e) => e,
            Drag::None if !self.drawing_polyline => self.edges_at(p),
            _ => Edges::default(),
        };
        let inside = self.drag == Drag::Draw || self.selection.contains(p.0, p.1);
        let movable = inside && !self.is_suggested() && self.tool == Tool::None && self.drag == Drag::None;
        match edges {
            Edges::LEFT | Edges::RIGHT => Cursor::LeftRight,
            Edges::TOP | Edges::BOTTOM => Cursor::UpDown,
            Edges(0) if self.drag == Drag::Move || movable => Cursor::Hand,
            Edges(0) if inside && self.tool == Tool::Text => Cursor::Text,
            _ => Cursor::Cross,
        }
    }

    /// Diameter of the brush to show at the pointer.
    pub fn brush(&self) -> Option<(Point, f64)> {
        let p = self.cursor?;
        let brush = match self.tool {
            Tool::Line | Tool::Pencil | Tool::Marker | Tool::Eraser => true,
            Tool::Mosaic => self.redaction() == Redaction::Brush,
            _ => false,
        };
        let on_edge = self.drag == Drag::None && !self.drawing_polyline && self.edges_at(p) != Edges::default();
        let inside = self.drag == Drag::Draw || self.selection.contains(p.0, p.1);
        (brush && !on_edge && inside).then(|| (p, self.stroke_width().max(6.0)))
    }

    /// Color of the brush, or `None` for tools without one.
    pub fn brush_color(&self) -> Option<u32> {
        (!matches!(self.tool, Tool::Mosaic | Tool::Eraser)).then(|| self.color())
    }

    pub fn hover(&mut self, p: Point, shift: bool) {
        self.cursor = Some(p);
        if self.drawing_polyline {
            self.move_last(p, shift);
        }
    }

    fn move_last(&mut self, p: Point, shift: bool) {
        let n = self.points.len();
        if n >= 2 {
            self.points[n - 1] = snap_line(p, self.points[n - 2], shift);
        }
    }

    pub fn down(&mut self, p: Point, clicks: isize, shift: bool) -> Option<Request> {
        self.cursor = Some(p);
        if self.drawing_polyline {
            if clicks >= 2 {
                self.finish_polyline();
            } else {
                self.move_last(p, shift);
                let last = *self.points.last()?;
                self.points.push(last);
            }
            return None;
        }
        if self.tool == Tool::ColorPicker {
            return Some(Request::PickColor(p));
        }
        let edges = self.edges_at(p);
        let inside = self.selection.contains(p.0, p.1);
        self.drag_from = p;
        self.before_drag = self.selection;
        if edges != Edges::default() {
            self.drag = Drag::Resize(edges);
        } else if self.tool == Tool::None {
            if inside && clicks == 2 {
                return Some(Request::Copy);
            }
            let moves = inside && !self.is_suggested();
            self.drag = if moves { Drag::Move } else { Drag::Select };
            return (!moves).then_some(Request::SelectionStarted);
        } else if inside {
            if self.tool == Tool::Text {
                return Some(Request::EditText { at: p, size: self.text_size(), color: self.color() });
            }
            self.points = vec![p];
            if self.tool == Tool::Line && self.line_kind() == LineKind::Polyline {
                self.points.push(p);
                self.drawing_polyline = true;
            } else {
                self.drag = Drag::Draw;
            }
        }
        None
    }

    pub fn drag(&mut self, p: Point, shift: bool) {
        self.cursor = Some(p);
        let from = self.drag_from;
        let (dx, dy) = (p.0 - from.0, p.1 - from.1);
        match self.drag {
            Drag::None => {}
            Drag::Select => self.selection = PixelRect::from_points(from.0, from.1, p.0, p.1, self.bounds),
            Drag::Move => self.selection = self.before_drag.moved(dx, dy, self.bounds),
            Drag::Resize(edges) => self.selection = self.before_drag.resized(edges, dx, dy, self.bounds),
            Drag::Draw if self.drags_area() => {
                let start = self.points[0];
                let end = match self.tool {
                    Tool::Line => snap_line(p, start, shift),
                    Tool::Mosaic if !self.redaction().snaps_to_square() => p,
                    _ => snap_square(p, start, shift),
                };
                self.points.truncate(1);
                self.points.push(end);
            }
            Drag::Draw => {
                if self.points.last().is_none_or(|l| (p.0 - l.0).hypot(p.1 - l.1) >= 1.0) {
                    self.points.push(p);
                }
            }
        }
    }

    pub fn up(&mut self) {
        match std::mem::take(&mut self.drag) {
            Drag::None => {}
            Drag::Draw => {
                let mark = self.preview();
                let points = std::mem::take(&mut self.points);
                let (first, last) = (points[0], points[points.len() - 1]);
                let far = (last.0 - first.0).hypot(last.1 - first.1) >= 2.0;
                if let Some(mark) = mark.filter(|_| far || !self.drags_area()) {
                    self.history.add(mark);
                }
            }
            drag => {
                if self.selection.w < MIN_SELECTION || self.selection.h < MIN_SELECTION {
                    self.selection = self.before_drag;
                    // A click where nothing is selected takes the window there.
                    if drag == Drag::Select && self.before_drag.is_empty() {
                        self.selection = self.window_under_pointer().unwrap_or_default();
                    }
                }
            }
        }
    }

    pub fn right_click(&mut self) -> Option<Request> {
        if self.drag != Drag::None {
            return None;
        }
        if self.drawing_polyline {
            self.finish_polyline();
            return None;
        }
        self.cancel()
    }

    /// Escape: leaves the innermost thing that is going on.
    pub fn cancel(&mut self) -> Option<Request> {
        if self.drawing_polyline {
            self.drawing_polyline = false;
            self.points.clear();
        } else if self.tool != Tool::None {
            self.tool = Tool::None;
        } else {
            return Some(Request::Close);
        }
        None
    }

    fn finish_polyline(&mut self) {
        self.drawing_polyline = false;
        self.points.pop();
        self.points.dedup();
        if let Some(mark) = self.preview() {
            self.history.add(mark);
        }
        self.points.clear();
    }

    /// `Return`, or a letter together with Command.
    pub fn key(&mut self, letter: Option<char>, shift: bool) -> Option<Request> {
        if self.selection.is_empty() || self.drag != Drag::None {
            return None;
        }
        match letter {
            None if self.drawing_polyline => {
                self.finish_polyline();
                None
            }
            None | Some('c') => self.command(Command::Copy),
            Some('s') => self.command(Command::Save),
            Some('t') => self.command(Command::Ocr),
            Some('z') if shift => self.command(Command::Redo),
            Some('z') => self.command(Command::Undo),
            Some('y') => self.command(Command::Redo),
            _ => None,
        }
    }

    pub fn clear_selection(&mut self) {
        self.selection = PixelRect::default();
        self.suggested = PixelRect::default();
        self.history.clear();
        self.points.clear();
        self.drawing_polyline = false;
        self.tool = Tool::None;
    }

    pub fn add_text(&mut self, text: &str, at: Point, size: f64, color: u32) {
        let text = text.trim();
        if !text.is_empty() {
            self.history.add(Mark { kind: Kind::Text(text.into()), points: vec![at], width: size, color });
        }
    }

    /// The drawing tools take over a picked color, but it is not saved.
    pub fn picked(&mut self, color: u32, at: Point) {
        self.palette.truncate(PALETTE.len());
        self.palette.push(color);
        for tool in [Tool::Shape, Tool::Line, Tool::Pencil, Tool::Text, Tool::Mosaic] {
            self.styles[tool as usize].0 = color;
        }
        self.copied = Some(at);
    }

    pub fn command(&mut self, command: Command) -> Option<Request> {
        if self.drawing_polyline {
            self.finish_polyline();
        }
        let tool = self.tool as usize;
        match command {
            Command::Tool(t) => {
                self.tool = if t == self.tool { Tool::None } else { t };
                self.suggested = PixelRect::default();
                return None;
            }
            Command::Undo => {
                self.history.undo();
                return None;
            }
            Command::Redo => {
                self.history.redo();
                return None;
            }
            Command::Copy => return Some(Request::Copy),
            Command::Save => return Some(Request::Save),
            Command::Pin => return Some(Request::Pin),
            Command::Ocr => return Some(Request::Ocr),
            Command::Scroll => return (!self.history.can_undo()).then_some(Request::Scroll),
            Command::Close => return Some(Request::Close),
            Command::Ellipse(on) => self.choices.shape_kind = Some(on.into()),
            Command::Line(kind) => self.choices.line_kind = Some(kind as i64),
            Command::Redaction(mode) => self.choices.mosaic_kind = Some(mode as i64),
            Command::Strength(s) => self.choices.mosaic_strength = Some(s.min(2).into()),
            Command::Size(s) => {
                self.styles[tool].1 = s.min(2);
                self.choices.sizes.insert(self.tool.name().into(), s.min(2).into());
            }
            Command::Color(i) => {
                let color = *self.palette.get(i)?;
                self.styles[tool].0 = color;
                self.choices.colors.insert(self.tool.name().into(), format!("#{color:06X}"));
            }
        }
        Some(Request::ChoicesChanged)
    }

    pub fn toolbar(&self) -> Vec<Item> {
        let tool = |symbol, tip, t| Item::Button {
            symbol,
            tip,
            command: Command::Tool(t),
            on: self.tool == t,
            enabled: true,
            primary: false,
        };
        let plain = |symbol, tip, command, enabled| Item::Button {
            symbol,
            tip,
            command,
            on: false,
            enabled,
            primary: command == Command::Copy,
        };
        vec![
            tool("square.on.circle", K::ShotShape, Tool::Shape),
            tool("arrow.up.right", K::ShotLine, Tool::Line),
            tool("pencil.tip", K::ShotPencil, Tool::Pencil),
            tool("highlighter", K::ShotMarker, Tool::Marker),
            tool("checkerboard.rectangle", K::ShotMosaic, Tool::Mosaic),
            tool("textformat", K::ShotText, Tool::Text),
            tool("eraser", K::ShotEraser, Tool::Eraser),
            tool("eyedropper", K::ShotPicker, Tool::ColorPicker),
            plain("doc.text.viewfinder", K::ShotOcrHint, Command::Ocr, true),
            plain("arrow.down.to.line.compact", K::ShotScrollHint, Command::Scroll, !self.history.can_undo()),
            Item::Separator,
            plain("arrow.uturn.backward", K::ShotUndo, Command::Undo, self.history.can_undo()),
            plain("arrow.uturn.forward", K::ShotRedo, Command::Redo, self.history.can_redo()),
            Item::Separator,
            plain("xmark", K::ShotCloseHint, Command::Close, true),
            plain("pin.fill", K::ShotPin, Command::Pin, true),
            plain("square.and.arrow.down", K::ShotSaveHint, Command::Save, true),
            plain("doc.on.doc", K::ShotCopyHint, Command::Copy, true),
        ]
    }

    /// Choices of the current tool, or nothing.
    pub fn options(&self) -> Vec<Item> {
        if matches!(self.tool, Tool::None | Tool::ColorPicker) {
            return Vec::new();
        }
        let button =
            |symbol, tip, command, on| Item::Button { symbol, tip, command, on, enabled: true, primary: false };
        let mut groups: Vec<Vec<Item>> = Vec::new();
        let mode = self.redaction();
        match self.tool {
            Tool::Shape => groups.push(vec![
                button("rectangle", K::ShotRectangle, Command::Ellipse(false), !self.ellipse()),
                button("circle", K::ShotEllipse, Command::Ellipse(true), self.ellipse()),
            ]),
            Tool::Line => {
                let kind = |symbol, tip, k| button(symbol, tip, Command::Line(k), self.line_kind() == k);
                groups.push(vec![
                    kind("arrow.up.right", K::ShotArrow, LineKind::Arrow),
                    kind("line.diagonal", K::ShotStraight, LineKind::Straight),
                    kind("point.topleft.down.to.point.bottomright.curvepath", K::ShotPolyline, LineKind::Polyline),
                ]);
            }
            Tool::Mosaic => {
                let kind = |symbol, tip, m| button(symbol, tip, Command::Redaction(m), mode == m);
                groups.push(vec![
                    kind("paintbrush.pointed", K::ShotMosaicBrush, Redaction::Brush),
                    kind("rectangle", K::ShotMosaicRect, Redaction::Rectangle),
                    kind("circle", K::ShotMosaicEllipse, Redaction::Ellipse),
                    kind("rectangle.inset.filled", K::ShotBlackout, Redaction::Blackout),
                    kind("aqi.medium", K::ShotBlur, Redaction::Blur),
                    kind("square.fill", K::ShotSolidRect, Redaction::SolidRectangle),
                    kind("circle.fill", K::ShotSolidEllipse, Redaction::SolidEllipse),
                ]);
                if mode.uses_strength() {
                    let level = |symbol, tip, s| button(symbol, tip, Command::Strength(s), self.strength() == s);
                    groups.push(vec![
                        level("squareshape.split.3x3", K::ShotMosaicFine, 0),
                        level("squareshape.split.2x2", K::ShotMosaicMedium, 1),
                        level("square.grid.2x2.fill", K::ShotMosaicCoarse, 2),
                    ]);
                }
            }
            _ => {}
        }
        if self.tool != Tool::Mosaic || mode == Redaction::Brush {
            let sizes = [(5.5, K::ShotSizeSmall), (9.5, K::ShotSizeMedium), (13.5, K::ShotSizeLarge)];
            let dot = |(i, (diameter, tip))| {
                let on = self.size() == i;
                Item::Dot { diameter, color: 0x292929, tip: Some(tip), command: Command::Size(i as u8), on }
            };
            groups.push(sizes.into_iter().enumerate().map(dot).collect());
        }
        if self.tool != Tool::Eraser && (self.tool != Tool::Mosaic || mode.uses_color()) {
            let dot = |(i, &color)| {
                let on = self.color() == color;
                Item::Dot { diameter: 13.5, color, tip: None, command: Command::Color(i), on }
            };
            groups.push(self.palette.iter().enumerate().map(dot).collect());
        }
        let mut items = Vec::new();
        for (i, group) in groups.into_iter().enumerate() {
            if i > 0 {
                items.push(Item::Separator);
            }
            items.extend(group);
        }
        items
    }
}

/// With Shift, makes both sides equal.
fn snap_square(p: Point, from: Point, shift: bool) -> Point {
    if !shift {
        return p;
    }
    let (dx, dy) = (p.0 - from.0, p.1 - from.1);
    let side = dx.abs().max(dy.abs());
    (from.0 + side.copysign(dx), from.1 + side.copysign(dy))
}

/// With Shift, turns to the nearest multiple of 45 degrees.
fn snap_line(p: Point, from: Point, shift: bool) -> Point {
    if !shift {
        return p;
    }
    let (dx, dy) = (p.0 - from.0, p.1 - from.1);
    let step = std::f64::consts::FRAC_PI_4;
    let angle = (dy.atan2(dx) / step).round() * step;
    let length = dx.hypot(dy);
    (from.0 + angle.cos() * length, from.1 + angle.sin() * length)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn editor() -> Editor {
        let mut e = Editor::new(1000, 600, ToolChoices::default(), None);
        e.down((100.0, 100.0), 1, false);
        e.drag((500.0, 400.0), false);
        e.up();
        e
    }

    fn stroke(e: &mut Editor, points: &[Point], shift: bool) {
        assert_eq!(e.down(points[0], 1, false), None);
        points[1..].iter().for_each(|p| e.drag(*p, shift));
        e.up();
    }

    #[test]
    fn selects_moves_and_resizes() {
        let mut e = editor();
        assert_eq!(e.selection, PixelRect::new(100, 100, 400, 300));
        assert!(e.shows_toolbar());
        assert_eq!(e.cursor_shape((300.0, 300.0)), Cursor::Hand);
        stroke(&mut e, &[(300.0, 300.0), (310.0, 280.0)], false);
        assert_eq!(e.selection, PixelRect::new(110, 80, 400, 300));
        assert_eq!(e.cursor_shape((509.0, 200.0)), Cursor::LeftRight);
        stroke(&mut e, &[(510.0, 380.0), (610.0, 480.0)], false);
        assert_eq!(e.selection, PixelRect::new(110, 80, 500, 400));
        // A click outside keeps the selection, and a drag replaces it.
        assert_eq!(e.down((20.0, 20.0), 1, false), Some(Request::SelectionStarted));
        assert!(!e.shows_toolbar());
        e.up();
        assert_eq!(e.selection.w, 500);
        assert_eq!(e.down((300.0, 300.0), 2, false), Some(Request::Copy));
    }

    #[test]
    fn windows_are_found() {
        let suggested = PixelRect::new(50, 50, 300, 200);
        let mut e = Editor::new(1000, 600, ToolChoices::default(), Some(suggested));
        assert_eq!(e.selection, suggested);
        assert_eq!(e.down((100.0, 100.0), 1, false), Some(Request::SelectionStarted), "a drag starts over");
        e.drag((200.0, 200.0), false);
        e.up();
        assert_eq!(e.selection, PixelRect::new(100, 100, 100, 100));

        let mut e = Editor::new(1000, 600, ToolChoices::default(), None);
        e.windows = vec![PixelRect::new(900, 500, 300, 300), PixelRect::new(0, 0, 1000, 600)];
        e.hover((950.0, 550.0), false);
        assert_eq!(e.window_under_pointer(), Some(PixelRect::new(900, 500, 100, 100)));
        e.down((950.0, 550.0), 1, false);
        e.up();
        assert_eq!(e.selection, PixelRect::new(900, 500, 100, 100));
    }

    #[test]
    fn draws_with_every_tool_and_undoes() {
        let mut e = editor();
        e.command(Command::Tool(Tool::Shape));
        assert_eq!(e.command(Command::Ellipse(true)), Some(Request::ChoicesChanged));
        stroke(&mut e, &[(200.0, 200.0), (250.0, 230.0)], true);
        assert_eq!(e.marks()[0].kind, Kind::Ellipse);
        assert_eq!(e.marks()[0].bounds(), (200.0, 200.0, 50.0, 50.0), "Shift makes a circle");
        stroke(&mut e, &[(200.0, 200.0), (201.0, 200.0)], false);
        assert_eq!(e.marks().len(), 1, "too small");

        e.command(Command::Tool(Tool::Mosaic));
        for mode in Redaction::ALL {
            e.command(Command::Redaction(mode));
            stroke(&mut e, &[(200.0, 200.0), (260.0, 240.0)], false);
            assert_eq!(e.marks().last().unwrap().kind, Kind::Redact { mode, strength: 1 });
        }
        e.command(Command::Tool(Tool::Pencil));
        e.command(Command::Size(2));
        e.command(Command::Color(4));
        stroke(&mut e, &[(200.0, 200.0), (200.2, 200.0), (220.0, 200.0), (240.0, 210.0)], false);
        let pencil = e.marks().last().unwrap();
        assert_eq!((pencil.points.len(), pencil.width, pencil.color), (3, 8.0, 0x1A82FF));
        assert_eq!(e.choices.colors["Pencil"], "#1A82FF");

        assert_eq!(e.command(Command::Scroll), None, "not with annotations");
        let count = e.marks().len();
        e.key(Some('z'), false);
        assert_eq!(e.marks().len(), count - 1);
        e.key(Some('z'), true);
        assert_eq!(e.marks().len(), count);
        assert_eq!(e.cancel(), None, "first leaves the tool");
        assert_eq!(e.cancel(), Some(Request::Close));
    }

    #[test]
    fn polylines_text_and_colors() {
        let mut e = editor();
        e.command(Command::Tool(Tool::Line));
        e.command(Command::Line(LineKind::Polyline));
        for p in [(200.0, 200.0), (250.0, 200.0), (250.0, 260.0)] {
            e.hover(p, false);
            e.down(p, 1, false);
            e.up();
        }
        assert_eq!(e.marks().len(), 0);
        e.down((250.0, 260.0), 2, false);
        assert_eq!(e.marks()[0].points, [(200.0, 200.0), (250.0, 200.0), (250.0, 260.0)]);
        let (shaft, head) = e.marks()[0].arrow();
        assert_eq!((shaft.len(), head.unwrap()[0]), (3, (250.0, 260.0)));

        e.command(Command::Tool(Tool::Text));
        let request = e.down((300.0, 300.0), 1, false);
        assert_eq!(request, Some(Request::EditText { at: (300.0, 300.0), size: 24.0, color: RED }));
        e.add_text("  ", (0.0, 0.0), 24.0, RED);
        e.add_text(" 你好 ", (0.0, 0.0), 24.0, RED);
        assert_eq!(e.marks().len(), 2);
        assert_eq!(e.marks()[1].kind, Kind::Text("你好".into()));

        e.command(Command::Tool(Tool::ColorPicker));
        assert_eq!(e.down((310.0, 310.0), 1, false), Some(Request::PickColor((310.0, 310.0))));
        e.picked(0x123456, (310.0, 310.0));
        e.command(Command::Tool(Tool::Shape));
        assert!(matches!(e.options().last(), Some(Item::Dot { color: 0x123456, on: true, .. })));
        assert!(e.choices.colors.is_empty(), "picked colors are not saved");
    }
}
