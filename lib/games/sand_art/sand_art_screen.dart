import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'dart:ui' as ui;
import 'package:easy_localization/easy_localization.dart' hide TextDirection;
import 'package:shared_preferences/shared_preferences.dart';
import '../../services/ad_service.dart';

/// 모래 아트 트럭 (Sand Art Trucks)
/// - 그림판에는 그림 모양대로 색 모래가 쌓여 있음
/// - 주차장의 차량을 탭하면 화살표 방향으로 빠져나가 도로 대기칸으로 이동
/// - 대기칸의 차량은 그림판 맨 아래줄에서 같은 색 모래를 실음 (위 모래는 아래로 떨어짐)
/// - 차량이 가득 차면 떠나고, 그림판을 모두 비우면 클리어
/// - 대기칸이 가득 차고 모두 실을 모래가 없으면 게임 오버

// ─── 팔레트 ─────────────────────────────────────────────
const List<Color> _palette = [
  Color(0xFFE53935), // 0 빨강
  Color(0xFF1E5FD8), // 1 파랑
  Color(0xFF2E9E3E), // 2 초록
  Color(0xFFFDD835), // 3 노랑
  Color(0xFFFB8C00), // 4 주황
  Color(0xFFF3EFE6), // 5 흰색
  Color(0xFF8E24AA), // 6 보라
  Color(0xFF7B4A2E), // 7 갈색
  Color(0xFFEC5A9A), // 8 분홍
  Color(0xFF4FC3F7), // 9 하늘
];

const int _lotCols = 12;
const double _cellPx = 26; // 주차장 한 칸 크기 (트럭이 잘 보이고 누르기 편한 크기)
const int _minLotRows = 9, _maxLotRows = 14;

/// 주차장 세로 칸 수: 화면 높이에 맞춰 레벨 시작 때 정함 (9~14)
int _lotRows = 12;
const int _baseSlots = 5;
const int _maxSlots = 10;
const double _lapSeconds = 4.0; // 트럭이 도로를 한 바퀴 도는 시간
/// 주차장에 여유 있게 들어가는 최대 차량 수 (칸 수의 약 28%, 최대 40): 12x9 → 30대, 12x12 이상 → 40대
int _maxTrucks() => min((_lotCols * _lotRows * 0.28).floor(), 40);

/// 레벨별 목표 차량 수: 레벨이 오를수록 많아짐
int _targetTrucks(int level) => min(18 + level * 2, _maxTrucks());

/// 중형 트럭 적재량 = 모래 수 / (목표 차량 수 × 1.02) 를 10 단위로 올림
/// (소형 40% × 0.8배 + 중형 40% × 1배 + 대형 20% × 1.5배 → 평균 1.02배)
int _carCapacityFor(int grains, int level) =>
    max(10, ((grains / (_targetTrucks(level) * 1.02)) / 10).ceil() * 10);

/// assets/sand_art/levels.json 의 그림 한 장
class _ArtLevel {
  final String title, artist;
  final int w, h;
  final List<Color> palette; // 그림 색 (최대 16)
  final List<int> groups; // 그림 색 → 트럭 색 계열
  final List<Color> truckColors; // 트럭 색 계열
  final String data;
  _ArtLevel(this.title, this.artist, this.w, this.h, this.palette, this.groups, this.truckColors, this.data);

  static Color _hex(Object c) => Color(0xFF000000 | int.parse(c as String, radix: 16));

  static List<_ArtLevel> parse(String json) => [
        for (final e in jsonDecode(json) as List)
          _ArtLevel(
            e['title'] as String,
            e['artist'] as String,
            e['w'] as int,
            e['h'] as int,
            [for (final c in e['palette'] as List) _hex(c)],
            // 예전 데이터(계열 없음)는 그림 색 = 트럭 색
            e['groups'] == null
                ? List.generate((e['palette'] as List).length, (i) => i)
                : [for (final g in e['groups'] as List) g as int],
            [for (final c in (e['truckColors'] ?? e['palette']) as List) _hex(c)],
            e['data'] as String,
          )
      ];
}

// ─── 그림 정의 (u: 0~4, v: 0~3 좌표계) ────────────────────
typedef _Fn = bool Function(double u, double v);

class _Shape {
  final int color;
  final _Fn test;
  const _Shape(this.color, this.test);
}

bool _circle(double u, double v, double cx, double cy, double r) =>
    (u - cx) * (u - cx) + (v - cy) * (v - cy) <= r * r;
bool _ellipse(double u, double v, double cx, double cy, double rx, double ry) =>
    ((u - cx) * (u - cx)) / (rx * rx) + ((v - cy) * (v - cy)) / (ry * ry) <= 1;
bool _rect(double u, double v, double x0, double y0, double x1, double y1) =>
    u >= x0 && u <= x1 && v >= y0 && v <= y1;
bool _tri(double u, double v, Offset a, Offset b, Offset c) {
  double s(Offset p1, Offset p2, double x, double y) =>
      (x - p2.dx) * (p1.dy - p2.dy) - (p1.dx - p2.dx) * (y - p2.dy);
  final d1 = s(a, b, u, v), d2 = s(b, c, u, v), d3 = s(c, a, u, v);
  final neg = d1 < 0 || d2 < 0 || d3 < 0, pos = d1 > 0 || d2 > 0 || d3 > 0;
  return !(neg && pos);
}

final List<List<_Shape>> _pictures = [
  // 사과
  [
    _Shape(9, (u, v) => true),
    _Shape(0, (u, v) => _circle(u, v, 1.75, 1.8, 0.95) || _circle(u, v, 2.35, 1.8, 0.95)),
    _Shape(7, (u, v) => _rect(u, v, 1.97, 0.35, 2.13, 0.95)),
    _Shape(2, (u, v) => _ellipse(u, v, 2.55, 0.6, 0.4, 0.18)),
  ],
  // 하트
  [
    _Shape(3, (u, v) => true),
    _Shape(0, (u, v) {
      final x = (u - 2.0) / 1.1, y = -(v - 1.4) / 1.1;
      final a = x * x + y * y - 1;
      return a * a * a - x * x * y * y * y <= 0;
    }),
    _Shape(5, (u, v) => _circle(u, v, 1.45, 0.95, 0.16)),
  ],
  // 바다 위 해
  [
    _Shape(9, (u, v) => true),
    _Shape(3, (u, v) => _circle(u, v, 2.0, 1.55, 0.75)),
    _Shape(5, (u, v) => _ellipse(u, v, 0.8, 0.6, 0.5, 0.2) || _ellipse(u, v, 3.2, 0.45, 0.45, 0.17)),
    _Shape(1, (u, v) => v > 1.95 + 0.08 * sin(u * 6)),
  ],
  // 버섯
  [
    _Shape(2, (u, v) => true),
    _Shape(5, (u, v) => _rect(u, v, 1.6, 1.4, 2.4, 2.75)),
    _Shape(0, (u, v) => _ellipse(u, v, 2.0, 1.45, 1.45, 1.05) && v <= 1.5),
    _Shape(5, (u, v) =>
        _circle(u, v, 1.5, 0.95, 0.22) || _circle(u, v, 2.4, 0.8, 0.25) || _circle(u, v, 2.95, 1.25, 0.18)),
    _Shape(7, (u, v) => v > 2.75),
  ],
  // 집
  [
    _Shape(9, (u, v) => true),
    _Shape(2, (u, v) => v > 2.5),
    _Shape(4, (u, v) => _rect(u, v, 1.0, 1.35, 3.0, 2.5)),
    _Shape(0, (u, v) => _tri(u, v, const Offset(0.7, 1.4), const Offset(2.0, 0.35), const Offset(3.3, 1.4))),
    _Shape(7, (u, v) => _rect(u, v, 1.75, 1.75, 2.25, 2.5)),
    _Shape(3, (u, v) => _rect(u, v, 1.2, 1.6, 1.55, 1.95) || _rect(u, v, 2.45, 1.6, 2.8, 1.95)),
  ],
  // 꽃
  [
    _Shape(1, (u, v) => true),
    _Shape(2, (u, v) => _rect(u, v, 1.92, 1.3, 2.08, 3.0) || _ellipse(u, v, 2.4, 2.3, 0.35, 0.14)),
    _Shape(8, (u, v) {
      for (int i = 0; i < 6; i++) {
        final a = i * pi / 3;
        if (_circle(u, v, 2.0 + 0.48 * cos(a), 1.05 + 0.48 * sin(a), 0.34)) return true;
      }
      return false;
    }),
    _Shape(3, (u, v) => _circle(u, v, 2.0, 1.05, 0.3)),
  ],
  // 물고기
  [
    _Shape(1, (u, v) => true),
    _Shape(4, (u, v) =>
        _ellipse(u, v, 1.8, 1.5, 1.15, 0.75) ||
        _tri(u, v, const Offset(2.7, 1.5), const Offset(3.6, 0.8), const Offset(3.6, 2.2))),
    _Shape(5, (u, v) => _circle(u, v, 1.15, 1.3, 0.2)),
    _Shape(9, (u, v) => _circle(u, v, 0.4, 0.6, 0.1) || _circle(u, v, 0.25, 0.3, 0.07)),
  ],
  // 나무
  [
    _Shape(9, (u, v) => true),
    _Shape(7, (u, v) => _rect(u, v, 1.75, 1.6, 2.25, 3.0)),
    _Shape(2, (u, v) => _circle(u, v, 2.0, 1.15, 0.85) || _circle(u, v, 1.4, 1.45, 0.5) || _circle(u, v, 2.6, 1.45, 0.5)),
    _Shape(0, (u, v) => _circle(u, v, 1.6, 0.9, 0.13) || _circle(u, v, 2.4, 1.2, 0.13) || _circle(u, v, 1.9, 1.6, 0.13)),
  ],
  // 돛단배
  [
    _Shape(9, (u, v) => true),
    _Shape(1, (u, v) => v > 2.3),
    _Shape(7, (u, v) => _tri(u, v, const Offset(0.9, 2.0), const Offset(3.1, 2.0), const Offset(2.6, 2.55)) ||
        _tri(u, v, const Offset(0.9, 2.0), const Offset(2.6, 2.55), const Offset(1.4, 2.55))),
    _Shape(5, (u, v) => _tri(u, v, const Offset(2.05, 0.35), const Offset(2.05, 1.85), const Offset(3.0, 1.85)) ||
        _tri(u, v, const Offset(1.95, 0.6), const Offset(1.95, 1.85), const Offset(1.2, 1.85))),
    _Shape(0, (u, v) => _rect(u, v, 2.05, 0.2, 2.35, 0.35)),
  ],
  // 아이스크림
  [
    _Shape(8, (u, v) => true),
    _Shape(4, (u, v) => _tri(u, v, const Offset(1.4, 1.4), const Offset(2.6, 1.4), const Offset(2.0, 2.95))),
    _Shape(5, (u, v) => _circle(u, v, 2.0, 1.0, 0.6) || _circle(u, v, 1.55, 1.3, 0.3) || _circle(u, v, 2.45, 1.3, 0.3)),
    _Shape(7, (u, v) => _circle(u, v, 2.0, 0.55, 0.38)),
    _Shape(0, (u, v) => _circle(u, v, 2.0, 0.12, 0.13)),
  ],
];

// ─── 모델 ───────────────────────────────────────────────
enum _VState { parked, exiting, toSlot, inSlot, leaving }

/// 8방향: 0 위, 1 오른쪽 위, 2 오른쪽, 3 오른쪽 아래, 4 아래, 5 왼쪽 아래, 6 왼쪽, 7 왼쪽 위
const List<Point<int>> _dirs = [
  Point(0, -1), Point(1, -1), Point(1, 0), Point(1, 1),
  Point(0, 1), Point(-1, 1), Point(-1, 0), Point(-1, -1),
];

class _Vehicle {
  final int x, y; // 꼬리 셀
  final int len; // 차지하는 칸 수: 소형·중형 2칸, 대형 3칸
  final int size; // 0 소형 (2칸, 짧게 그림), 1 중형 (2칸), 2 대형 (3칸)
  final int dir; // 0~7 (_dirs)
  int color = 0;
  int capacity = 0;
  int remaining = 0;
  int inFlight = 0;
  _VState state = _VState.parked;
  int slot = -1;
  double t = 0; // 애니메이션 진행
  double exitDist = 0; // 진행 방향 칸 수
  Offset exitFrom = Offset.zero, exitTo = Offset.zero;
  double pathLen = 0; // 주차장 밖에서 도로 입구까지 곡선 길이 (px)
  double bump = 0, bumpDist = 0; // 막힘 애니메이션
  double pourTimer = 0;
  double roadU = 0; // 도로 위 위치 (도로 왼쪽 끝에서 트럭 가운데까지의 거리, px)
  bool queued = false; // 도로 입구가 막혀 들어갈 차례를 기다리는 중
  int dispatchNo = 0; // 주차장에서 출발한 순서 (같은 색 트럭은 먼저 출발한 트럭부터 채움)

  _Vehicle(this.x, this.y, this.len, this.dir, [this.size = 1]);

  Point<int> get v => _dirs[dir];
  bool get diagonal => dir.isOdd;

  /// 차지하는 셀 (꼬리 → 머리)
  List<Point<int>> cells() => List.generate(len, (i) => Point(x + v.x * i, y + v.y * i));

  bool inLot() => cells().every((p) => p.x >= 0 && p.y >= 0 && p.x < _lotCols && p.y < _lotRows);

  /// 진행 방향의 셀들 (가까운 순, 주차장 밖에 나가기 전까지)
  List<Point<int>> path() {
    final r = <Point<int>>[];
    var px = x + v.x * (len - 1) + v.x, py = y + v.y * (len - 1) + v.y;
    while (px >= 0 && py >= 0 && px < _lotCols && py < _lotRows) {
      r.add(Point(px, py));
      px += v.x;
      py += v.y;
    }
    return r;
  }

  /// 위쪽(0)을 기준으로 시계 방향 회전각
  double get angle => dir * pi / 4;

  /// 대각선 한 칸 이동이 지나가는 2x2 칸 모서리 번호 (두 대각선이 X자로 겹치는지 판정용)
  static int corner(Point<int> p, Point<int> d) => min(p.y, p.y + d.y) * 64 + min(p.x, p.x + d.x);

  /// 차량 몸통이 지나는 모서리들 (대각선 차량만)
  List<int> bodyCorners() {
    if (!diagonal) return const [];
    final cs = cells();
    return [for (int i = 0; i < len - 1; i++) corner(cs[i], v)];
  }

  /// 빠져나가는 길에 지나는 모서리들 (가까운 순, 대각선 차량만) - path()와 같은 순서
  List<int> pathCorners() {
    if (!diagonal) return const [];
    var p = cells().last;
    final r = <int>[];
    for (final q in path()) {
      r.add(corner(p, v));
      p = q;
    }
    return r;
  }
}

/// 열별 모래 더미 + "맨 아래 색 → 열 목록" 색인 (모래가 수천 알이어도 빠르게 고르기 위함)
class _Board {
  final List<List<int>> cols; // 각 열: 위→아래 순서, 마지막 원소가 맨 아래 모래
  final List<List<int>> byColor; // 트럭 색 계열별: 맨 아래 모래가 그 계열인 열 번호들
  final List<int> pos; // 열 → byColor 안의 위치
  final List<int> groupOf; // 그림 색 → 트럭 색 계열

  _Board(this.cols, int nGroups, this.groupOf)
      : byColor = List.generate(nGroups, (_) => <int>[]),
        pos = List.filled(cols.length, -1) {
    for (int c = 0; c < cols.length; c++) {
      if (cols[c].isNotEmpty) _add(c, groupOf[cols[c].last]);
    }
  }

  _Board.copy(_Board o)
      : cols = [for (final c in o.cols) List<int>.of(c)],
        byColor = [for (final l in o.byColor) List<int>.of(l)],
        pos = List<int>.of(o.pos),
        groupOf = o.groupOf;

  void _add(int c, int color) {
    pos[c] = byColor[color].length;
    byColor[color].add(c);
  }

  void _remove(int c, int color) {
    final l = byColor[color];
    final i = pos[c];
    final last = l.removeLast();
    if (last != c) {
      l[i] = last;
      pos[last] = i;
    }
    pos[c] = -1;
  }

  bool has(int color) => byColor[color].isNotEmpty;

  /// 맨 아래가 [color]인 열 하나를 무작위로 (없으면 -1)
  int pick(int color, Random rng) {
    final l = byColor[color];
    return l.isEmpty ? -1 : l[rng.nextInt(l.length)];
  }

  int version = 0; // 모래가 빠질 때마다 증가 (화면용 모래 더미 다시 계산)

  /// [c]열 맨 아래 모래 한 알 빼기 (위 모래가 한 칸 내려옴).
  /// 열이 완전히 비면 양옆 모래가 실제로 무너져 들어와 구멍을 메움 (수직 절벽 방지, 실을 수도 있음)
  void take(int c) {
    final col = cols[c];
    final color = col.removeLast();
    _remove(c, groupOf[color]);
    if (col.isNotEmpty) {
      _add(c, groupOf[col.last]);
    } else {
      _collapseInto(c);
    }
    version++;
  }

  static const int collapseDiff = 2;

  /// 빈 열 [hole] 주변 높이 차가 collapseDiff 이하가 될 때까지 모래를 덩어리로 흘려보냄
  void _collapseInto(int hole) {
    final queue = <int>[hole];
    int guard = 0;
    while (queue.isNotEmpty && guard++ < 4000) {
      final x = queue.removeLast();
      for (final n in [x - 1, x + 1]) {
        if (n < 0 || n >= cols.length) continue;
        final d = cols[n].length - cols[x].length;
        if (d > collapseDiff) {
          _moveTop(n, x, (d - collapseDiff + 1) ~/ 2);
          queue..add(x)..add(n);
        } else if (-d > collapseDiff) {
          // 옆이 이미 비어 있던 열이어도 흘러 들어감 (빈 열 옆 수직 절벽 방지)
          _moveTop(x, n, (-d - collapseDiff + 1) ~/ 2);
          queue..add(x)..add(n);
        }
      }
    }
  }

  /// [from]열 맨 위 [k]알을 [to]열 맨 위로 (덩어리째)
  void _moveTop(int from, int to, int k) {
    k = min(k, cols[from].length - 1); // 보내는 열은 비우지 않음
    if (k <= 0) return;
    final block = cols[from].sublist(0, k);
    cols[from].removeRange(0, k);
    final wasEmpty = cols[to].isEmpty;
    cols[to].insertAll(0, block);
    if (wasEmpty) _add(to, groupOf[cols[to].last]); // 빈 열에 떨어진 모래가 새 맨 아래
  }

  /// 화면에 보일 모래 더미: 게임 규칙(어느 열에서 실리는지)은 그대로 두고,
  /// 옆 열보다 [diff]알 넘게 높은 열의 맨 위 알갱이를 낮은 옆 열 위로 흘려 자연스러운 비탈로 보이게 함.
  /// (빈 열 위로도 흘러내려 절벽이 생기지 않게 함 - 화면에만 보이는 모습)
  List<List<int>> displayCols(int diff) {
    final n = cols.length;
    // 1) 높이(숫자)만으로 먼저 무너뜨려 보고, 이웃 사이로 옮겨야 할 알갱이 수(흐름)를 기록
    final h = [for (final c in cols) c.length];
    final flow = List<int>.filled(n, 0); // flow[x]: x → x+1 로 옮길 양 (음수면 x+1 → x)
    bool moved = true;
    int guard = 0;
    while (moved && guard++ < 2000) {
      moved = false;
      for (int x = 0; x < n - 1; x++) {
        final d = h[x] - h[x + 1];
        if (d > diff) {
          final k = (d - diff + 1) ~/ 2;
          h[x] -= k;
          h[x + 1] += k;
          flow[x] += k;
          moved = true;
        } else if (-d > diff) {
          final k = (-d - diff + 1) ~/ 2;
          h[x + 1] -= k;
          h[x] += k;
          flow[x] -= k;
          moved = true;
        }
      }
    }
    // 2) 실제 알갱이를 맨 위에서부터 덩어리로 옮김 (오른쪽 흐름은 왼→오, 왼쪽 흐름은 오→왼 순서)
    final out = [for (final c in cols) List<int>.of(c)];
    void move(int from, int to, int k) {
      k = min(k, out[from].length);
      if (k <= 0) return;
      final block = out[from].sublist(0, k);
      out[from].removeRange(0, k);
      out[to].insertAll(0, block);
    }
    for (int x = 0; x < n - 1; x++) {
      if (flow[x] > 0) move(x, x + 1, flow[x]);
    }
    for (int x = n - 2; x >= 0; x--) {
      if (flow[x] < 0) move(x + 1, x, -flow[x]);
    }
    return out;
  }

}

class _Grain {
  final int color;
  final Offset from;
  final _Vehicle owner;
  final double jitter;
  double t = 0;
  _Grain(this.color, this.from, this.owner, this.jitter);
}

// ─── 화면 ───────────────────────────────────────────────
class SandArtScreen extends StatefulWidget {
  const SandArtScreen({super.key});

  @override
  State<SandArtScreen> createState() => _SandArtScreenState();
}

class _SandArtScreenState extends State<SandArtScreen> with SingleTickerProviderStateMixin {
  static const _prefKey = 'sand_art_level';
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  final Random _rng = Random();

  int level = 1;
  int gw = 24, gh = 18; // 그림 크기
  List<_ArtLevel> artLevels = [];
  List<Color> palette = _palette;
  String artTitle = '';
  int carCap = 24, smallCap = 20, busCap = 36; // 레벨별 적재량 (소형 0.8배 / 중형 1배 / 대형 1.5배)
  List<List<int>> target = [];
  _Board board = _Board([], 0, const []); // 그림판 모래
  List<int> groupOf = []; // 그림 색 → 트럭 색 계열
  List<Color> truckColors = []; // 트럭 색 계열
  List<double> colOff = []; // 열별 낙하 애니메이션 오프셋 (셀 단위)
  int totalGrains = 0;
  int taken = 0;
  List<_Vehicle> vehicles = [];
  List<_Grain> grains = [];
  int slotCount = _baseSlots;
  List<_Vehicle?> slots = [];
  bool ready = false;
  bool simulation = false; // 레벨 생성 때 도로 규칙을 미리 돌려보는 가상 게임 (저장·알림 없음)
  bool ended = false;
  bool preparing = false; // 레벨 만드는 중 ("그림 준비 중" 표시)
  String? toast;
  double toastT = 0;

  int fitRows = 0; // 현재 화면에 맞는 주차장 세로 칸 수 (0 = 아직 모름)

  // 화면용 모래 더미 (모래가 옆으로 흘러내린 모습) - 판이 바뀔 때만 다시 계산
  static const int slideDiff = 2;
  List<List<int>>? _view;
  int _viewVersion = -1;
  _Board? _viewBoard;
  List<List<int>> viewCols() {
    if (_view == null || _viewVersion != board.version || !identical(_viewBoard, board)) {
      _view = board.displayCols(slideDiff);
      _viewVersion = board.version;
      _viewBoard = board;
    }
    return _view!;
  }

  // 입체 구슬 그림 (구슬 하나를 미리 그려두고 색만 바꿔 한 번에 찍음)
  static const double beadSprite = 64;
  ui.Image? beadImg, glossImg;
  List<int> paletteArgb = [];
  bool pendingStart = false;

  // 레이아웃 캐시
  Rect canvasRect = Rect.zero, roadRect = Rect.zero, lotRect = Rect.zero;
  double cell = 0;
  double contentW = 0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick)..start();
    AdService().loadRewardedAd(); // 칸 추가 광고 미리 준비
    _makeBeadSprites();
    _loadLevel();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  /// 구슬 몸통(가운데 밝고 테두리 어두운 회색 → 색을 곱해 씀)과 반짝이는 점을 이미지로 준비
  Future<void> _makeBeadSprites() async {
    const sz = beadSprite;
    const c = Offset(sz / 2, sz / 2);
    final r1 = ui.PictureRecorder();
    final c1 = Canvas(r1);
    c1.drawCircle(
        c,
        sz * 0.47,
        Paint()
          ..shader = ui.Gradient.radial(const Offset(sz * 0.42, sz * 0.4), sz * 0.55,
              const [Color(0xFFFFFFFF), Color(0xFFF0F0F0), Color(0xFFA6A6A6)], const [0.0, 0.6, 1.0]));
    final r2 = ui.PictureRecorder();
    final c2 = Canvas(r2);
    c2.drawCircle(
        const Offset(sz * 0.36, sz * 0.32),
        sz * 0.14,
        Paint()
          ..shader = ui.Gradient.radial(const Offset(sz * 0.36, sz * 0.32), sz * 0.14,
              const [Color(0xCCFFFFFF), Color(0x00FFFFFF)]));
    final a = await r1.endRecording().toImage(sz.toInt(), sz.toInt());
    final b = await r2.endRecording().toImage(sz.toInt(), sz.toInt());
    beadImg = a;
    glossImg = b;
    if (mounted) setState(() {});
  }

  Future<void> _loadLevel() async {
    try {
      final p = await SharedPreferences.getInstance();
      level = p.getInt(_prefKey) ?? 1;
    } catch (_) {}
    try {
      artLevels = _ArtLevel.parse(await rootBundle.loadString('assets/sand_art/levels.json'));
    } catch (_) {
      artLevels = []; // 없으면 기본 도형 그림 사용
    }
    if (fitRows == 0) {
      pendingStart = true; // 화면 크기를 알고 나서 시작 (주차장 크기를 정해야 함)
      if (mounted) setState(() {});
    } else {
      _startLevel();
    }
  }

  Future<void> _saveLevel() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_prefKey, level);
    } catch (_) {}
  }

  /// "그림 준비 중"을 먼저 화면에 보여준 뒤 레벨 생성 (복잡한 그림은 조금 걸릴 수 있음)
  void _prepareLevel() {
    setState(() => preparing = true);
    Future.delayed(const Duration(milliseconds: 60), () {
      if (!mounted) return;
      _startLevel();
      setState(() => preparing = false);
    });
  }

  // ─── 레벨 생성 ─────────────────────────────────────────
  /// 레벨별 그림 보기: (그림에서 잘라 쓸 비율, 모래 한 알이 원본 몇 칸×몇 칸인지).
  /// 낮은 레벨은 모래 수를 줄이되 그림 전체를 굵게 만들지 않고, 주인공 부분만 잘라 형태가 보이게 함.
  /// 1~30레벨: 가로세로 60% 영역 · 2.4칸,  31~60: 80% · 2.4칸,  61~90: 전체 · 2칸,  91~: 전체 · 원본
  static (double, double) _viewFor(int level) => switch ((level - 1) ~/ 30) {
        0 => (0.6, 2.4),
        1 => (0.8, 2.4),
        2 => (1.0, 2.0),
        _ => (1.0, 1.0),
      };

  /// 그림에서 가로세로 [c] 비율 크기의 창을, 눈에 띄는 부분(그림에 드문 색, 바탕색이 아닌 곳)이 가장 많은 곳으로 잘라냄.
  /// 가운데에 가까운 곳을 조금 더 선호.
  void _focusCrop(double c) {
    if (c >= 1) return;
    final cw = max(4, (gw * c).round()), ch = max(4, (gh * c).round());
    int dist2(int a, int b) {
      final x = palette[a], y = palette[b];
      final dr = (x.r - y.r) * 255, dg = (x.g - y.g) * 255, db = (x.b - y.b) * 255;
      return (dr * dr + dg * dg + db * db).round();
    }
    // 바탕색: 테두리에서 가장 많이 나온 색
    final cnt = List.filled(palette.length, 0);
    for (int x = 0; x < gw; x++) { cnt[target[0][x]]++; cnt[target[gh - 1][x]]++; }
    for (int y = 0; y < gh; y++) { cnt[target[y][0]]++; cnt[target[y][gw - 1]]++; }
    int bg = 0;
    for (int i = 1; i < cnt.length; i++) { if (cnt[i] > cnt[bg]) bg = i; }
    // 색별 드문 정도 (그림 전체에서 적게 나온 색일수록 1에 가까움)
    final freq = List.filled(palette.length, 0);
    for (final row in target) {
      for (final v in row) { freq[v]++; }
    }
    final total = gw * gh;
    final rare = [for (final f in freq) f == 0 ? 0.0 : min(1.0, log(total / f) / log(60))];
    // 칸별 관심도 → 누적합
    final sat = List.generate(gh + 1, (_) => List.filled(gw + 1, 0.0));
    for (int y = 0; y < gh; y++) {
      double row = 0;
      for (int x = 0; x < gw; x++) {
        final v = target[y][x];
        double sc = (dist2(v, bg) > 60 * 60 ? 0.5 : 0.0) + rare[v];
        if (x + 1 < gw && dist2(v, target[y][x + 1]) > 35 * 35) sc += 0.15;
        if (y + 1 < gh && dist2(v, target[y + 1][x]) > 35 * 35) sc += 0.15;
        row += sc;
        sat[y + 1][x + 1] = sat[y][x + 1] + row;
      }
    }
    double best = -1;
    int bx = (gw - cw) ~/ 2, by = (gh - ch) ~/ 2;
    final mx = max(1, gw - cw), my = max(1, gh - ch);
    for (int y = 0; y <= gh - ch; y++) {
      for (int x = 0; x <= gw - cw; x++) {
        final sum = sat[y + ch][x + cw] - sat[y][x + cw] - sat[y + ch][x] + sat[y][x];
        final dx = (x - (gw - cw) / 2) / mx, dy = (y - (gh - ch) / 2) / my;
        final score = sum * (1 - 0.3 * sqrt(dx * dx + dy * dy) * 2);
        if (score > best) { best = score; bx = x; by = y; }
      }
    }
    target = [for (int y = 0; y < ch; y++) target[by + y].sublist(bx, bx + cw)];
    gw = cw;
    gh = ch;
  }

  /// 약 [f]×[f] 칸(소수 가능)을 가장 많이 나온 색 하나로 합쳐 그림을 작게 만듦
  void _coarsen(double f) {
    final nw = max(1, (gw / f).floor()), nh = max(1, (gh / f).floor());
    final sx = gw / nw, sy = gh / nh;
    final cnt = List.filled(palette.length, 0);
    target = List.generate(nh, (r) => List.generate(nw, (c) {
          cnt.fillRange(0, cnt.length, 0);
          final y0 = (r * sy).floor(), y1 = max(y0 + 1, ((r + 1) * sy).floor());
          final x0 = (c * sx).floor(), x1 = max(x0 + 1, ((c + 1) * sx).floor());
          int best = target[y0][x0];
          for (int y = y0; y < y1; y++) {
            for (int x = x0; x < x1; x++) {
              final v = target[y][x];
              if (++cnt[v] > cnt[best]) best = v;
            }
          }
          return best;
        }));
    gw = nw;
    gh = nh;
  }

  void _startLevel([int artShift = 0]) {
    if (fitRows > 0) _lotRows = fitRows;
    if (artLevels.isNotEmpty) {
      // 명화 레벨 (레벨 수를 넘으면 처음부터 반복)
      final art = artLevels[(level - 1 + artShift) % artLevels.length];
      gw = art.w;
      gh = art.h;
      palette = art.palette;
      groupOf = art.groups;
      truckColors = art.truckColors;
      artTitle = art.artist.isEmpty ? art.title : '${art.title} · ${art.artist}';
      target = List.generate(gh, (r) => List.generate(gw, (c) => art.data.codeUnitAt(r * gw + c) - 48));
      // 낮은 레벨은 주인공 부분만 잘라 모래 수를 줄이고, 30레벨마다 더 넓게·잘게
      final (crop, f) = _viewFor(level);
      _focusCrop(crop);
      if (f > 1) _coarsen(f);
    } else {
      gw = min(24 + (level - 1) * 2, 32);
      gh = (gw * 3 / 4).round();
      palette = _palette;
      groupOf = List.generate(_palette.length, (i) => i);
      truckColors = _palette;
      artTitle = '';
      final pic = _pictures[(level - 1) % _pictures.length];
      target = List.generate(gh, (r) => List.generate(gw, (c) {
        final u = (c + 0.5) / gw * 4, v = (r + 0.5) / gh * 3;
        int col = 0;
        for (final s in pic) {
          if (s.test(u, v)) col = s.color;
        }
        return col;
      }));
    }
    paletteArgb = [for (final c in palette) c.toARGB32()];
    // 새 그림 비율로 화면 배치를 다시 계산 (도로 규칙 검증이 실제 그림판 폭을 쓰도록)
    if (_layoutSize != null) _computeLayout(_layoutSize!.width, _layoutSize!.height);
    carCap = _carCapacityFor(gw * gh, level);
    smallCap = max(10, (carCap * 0.8 / 10).round() * 10);
    busCap = (carCap * 1.5 / 10).round() * 10;

    final nColors = {for (final row in target) ...row}.length;
    final targetCount = (gw * gh / (carCap * 1.02)).ceil() + nColors + 2;
    List<_Vehicle>? result;
    for (int attempt = 0; attempt < 80 && result == null; attempt++) {
      final layout = _genLayout(targetCount);
      // 대기칸 5칸 기준으로 생성 (아래 무작위 검증 플레이도 5칸 기준이라 여유칸 시도는 시간만 낭비했음)
      result = _assignColors(layout, _baseSlots);
      // 실제 게임처럼 매번 다른 열에서 실어도 끝까지 풀리는지 3번 더 확인
      if (result != null && !_verifyPlay(result, 3)) result = null;
      // 실제 도로 규칙(이동·트럭 아래에서만 싣기·입구 양보)으로 끝까지 풀리는지 가상으로 돌려봄
      if (result != null && canvasRect.width > 0 && !_verifyRoad(result)) result = null;
    }
    if (result == null && artLevels.isNotEmpty && artShift < artLevels.length - 1) {
      // 그래도 안 되면 다음 그림으로 대체 (빈 레벨 방지)
      _startLevel(artShift + 1);
      return;
    }
    vehicles = result ?? [];
    board = _initBoard();
    colOff = List.filled(gw, 0.0);
    totalGrains = gw * gh;
    taken = 0;
    grains = [];
    slotCount = _baseSlots;
    slots = List.filled(_maxSlots, null);
    ended = false;
    ready = true;
    if (mounted) setState(() {});
  }

  /// 배치 순서대로: 각 차량의 경로는 앞서 배치된 차량과 겹치지 않음
  /// → 역순으로 빼면 항상 풀 수 있음. 반환 리스트는 "제거 순서".
  List<_Vehicle> _genLayout(int target) {
    final occ = List.generate(_lotRows, (_) => List<_Vehicle?>.filled(_lotCols, null));
    final usedCorners = <int>{};
    final placed = <_Vehicle>[];
    int tries = 0;
    while (placed.length < target + 8 && tries < 8000) {
      tries++;
      // 소형(2칸, 짧게) 40%, 중형(2칸) 40%, 대형(3칸) 20%
      final r = _rng.nextDouble();
      final size = r < 0.4 ? 0 : (r < 0.8 ? 1 : 2);
      final len = size == 2 ? 3 : 2;
      final v = _Vehicle(_rng.nextInt(_lotCols), _rng.nextInt(_lotRows), len, _rng.nextInt(8), size);
      if (!v.inLot()) continue;
      if (v.cells().any((p) => occ[p.y][p.x] != null)) continue;
      if (v.path().any((p) => occ[p.y][p.x] != null)) continue;
      // 대각선 차량끼리 X자로 겹치거나, 빠져나가는 길이 다른 대각선 차량을 가로지르지 않게
      if (v.bodyCorners().any(usedCorners.contains)) continue;
      if (v.pathCorners().any(usedCorners.contains)) continue;
      usedCorners.addAll(v.bodyCorners());
      // 마주보는 차량끼리 영원히 막히지 않도록 경로 위 기존 차량은 이미 위에서 배제됨
      for (final p in v.cells()) { occ[p.y][p.x] = v; }
      placed.add(v);
    }
    return placed.reversed.toList();
  }

  _Board _initBoard() =>
      _Board(List.generate(gw, (c) => [for (int r = 0; r < gh; r++) target[r][c]]), truckColors.length, groupOf);

  int _capOf(_Vehicle v) => v.size == 2 ? busCap : (v.size == 0 ? smallCap : carCap);

  /// 대기칸 차량들([slotColor], [slotNeed])이 실을 수 있는 만큼 싣기. 실은 모래 수 반환.
  int _simPour(_Board sim, List<int> slotColor, List<int> slotNeed) {
    // 도로에서처럼: 색이 다른 트럭들은 한 알씩 번갈아 싣고, 같은 색 트럭은 먼저 온 트럭부터 채움
    int removed = 0;
    bool progress = true;
    while (progress) {
      progress = false;
      final seen = <int>{};
      for (int i = 0; i < slotColor.length; i++) {
        if (slotNeed[i] <= 0) continue;
        if (!seen.add(slotColor[i])) continue; // 같은 색에서 먼저 온 트럭이 아직 덜 참
        final c = sim.pick(slotColor[i], _rng);
        if (c < 0) continue;
        sim.take(c);
        slotNeed[i]--;
        removed++;
        progress = true;
      }
    }
    for (int i = slotColor.length - 1; i >= 0; i--) {
      if (slotNeed[i] == 0) {
        slotColor.removeAt(i);
        slotNeed.removeAt(i);
      }
    }
    return removed;
  }

  /// 제거 순서대로 차량을 대기칸(여유 1칸 남김)에 넣는다고 시뮬레이션하여 색/용량 결정.
  /// 새 차량의 색은 "넣었을 때 가장 많이 실리고 대기칸이 덜 막히는 색"을 미리 계산해 고름.
  /// 각 색의 마지막 차량은 남은 양만큼만 실음.
  List<_Vehicle>? _assignColors(List<_Vehicle> order, int simSlotLimit) {
    final sim = _initBoard();
    final count = <int, int>{};
    for (final row in target) {
      for (final c in row) { count[groupOf[c]] = (count[groupOf[c]] ?? 0) + 1; }
    }
    final assigned = <int, int>{for (final k in count.keys) k: 0};
    int left = gw * gh;
    final slotColor = <int>[], slotNeed = <int>[];
    final used = <_Vehicle>[];
    int idx = 0;
    while (true) {
      left -= _simPour(sim, slotColor, slotNeed);
      if (left == 0) return used;
      if (slotColor.length >= simSlotLimit || idx >= order.length) return null;
      final v = order[idx++];
      // 후보 색: 맨 아래줄에 보이고 아직 배정 안 된 모래가 남은 색
      // 맨 아래줄에 많이 보이는 색 계열 4개까지만 미리 계산 (모래가 많아도 빠르게)
      final cands = [for (final k in count.keys) if (sim.has(k) && assigned[k]! < count[k]!) k]
        ..sort((a, b) => sim.byColor[b].length.compareTo(sim.byColor[a].length));
      if (cands.isEmpty) return null;
      if (cands.length > 4) cands.removeRange(4, cands.length);
      // 각 후보를 넣어보고 평가: 대기칸에 남는 차 수(적을수록 좋음), 실린 양(많을수록 좋음)
      final scored = <MapEntry<int, double>>[];
      for (final color in cands) {
        final cap = min(_capOf(v), count[color]! - assigned[color]!);
        final simCopy = _Board.copy(sim);
        final sc = [...slotColor, color], sn = [...slotNeed, cap];
        final got = _simPour(simCopy, sc, sn);
        scored.add(MapEntry(color, -sc.length * 1000.0 + got + _rng.nextDouble() * 30));
      }
      scored.sort((x, y) => y.value.compareTo(x.value));
      // 상위 2개 중 랜덤 (변화를 주기 위해)
      final color = scored[scored.length > 1 && _rng.nextDouble() < 0.3 ? 1 : 0].key;
      final cap = min(_capOf(v), count[color]! - assigned[color]!);
      assigned[color] = assigned[color]! + cap;
      v.color = color;
      v.capacity = cap;
      v.remaining = cap;
      slotColor.add(color);
      slotNeed.add(cap);
      used.add(v);
    }
  }

  /// 정해진 트럭 순서로, 대기칸 5칸 규칙으로 [times]번 끝까지 실어봄 (매번 실을 열을 무작위로)
  bool _verifyPlay(List<_Vehicle> order, int times) {
    for (int t = 0; t < times; t++) {
      final b = _initBoard();
      final sc = <int>[], sn = <int>[];
      int idx = 0, left = gw * gh;
      while (true) {
        left -= _simPour(b, sc, sn);
        if (left == 0) break;
        if (sc.length >= _baseSlots || idx >= order.length) return false;
        sc.add(order[idx].color);
        sn.add(order[idx].capacity);
        idx++;
      }
    }
    return true;
  }

  /// 이 레벨을 실제 게임과 같은 도로 규칙으로 [order] 순서대로 끝까지 플레이해 봄 (화면·저장 없이 빠르게).
  /// 트럭은 대기칸이 비는 대로 출발. 다 비우면 true, 막히면 false.
  bool _verifyRoad(List<_Vehicle> order) {
    final sim = _SandArtScreenState()
      ..simulation = true
      ..ready = true
      ..gw = gw
      ..gh = gh
      ..target = target
      ..palette = palette
      ..groupOf = groupOf
      ..truckColors = truckColors
      ..carCap = carCap
      ..smallCap = smallCap
      ..busCap = busCap
      ..canvasRect = canvasRect
      ..roadRect = roadRect
      ..lotRect = lotRect
      ..landscape = landscape
      ..cell = cell
      ..contentW = contentW
      ..slotCount = _baseSlots
      ..slots = List.filled(_maxSlots, null);
    sim.board = sim._initBoard();
    sim.colOff = List.filled(gw, 0.0);
    sim.totalGrains = gw * gh;
    final plan = [
      for (final v in order)
        _Vehicle(v.x, v.y, v.len, v.dir, v.size)
          ..color = v.color
          ..capacity = v.capacity
          ..remaining = v.capacity
    ];
    sim.vehicles = List.of(plan);
    int next = 0;
    var now = Duration.zero;
    const frame = Duration(microseconds: 33333); // 30fps 로 빠르게
    for (int f = 0; f < 30 * 900; f++) {
      if (sim._reservedSlots < sim.slotCount && next < plan.length) {
        final v = plan[next];
        final si = sim.slots.indexWhere((x) => x == null);
        if (si >= 0 && si < sim.slotCount) {
          sim.slots[si] = v;
          v.slot = si;
          v.state = _VState.toSlot; // 주차장에서 빠져나오는 시간은 생략
          v.t = 0;
          v.exitTo = roadStart;
          v.dispatchNo = ++sim._dispatchCounter;
          next++;
        }
      }
      now += frame;
      sim._tick(now);
      if (sim.ended) return sim.taken >= sim.totalGrains;
    }
    return false;
  }

  // ─── 입력 ─────────────────────────────────────────────
  int get _reservedSlots => slots.take(slotCount).where((s) => s != null).length;
  int _dispatchCounter = 0;

  /// 같은 색 트럭 중 먼저 출발해 아직 덜 찬 트럭이 있으면 그 트럭이 먼저 실음
  /// (레벨 생성 때의 풀이 계산과 같은 순서 → 같은 색 트럭들이 모래를 나눠 실어 모두 덜 찬 채 막히는 것을 방지)
  bool _myTurnToLoad(_Vehicle v) {
    for (final o in vehicles) {
      if (o != v && o.state == _VState.inSlot && !o.queued && o.color == v.color && o.remaining > 0 &&
          o.dispatchNo < v.dispatchNo) {
        return false;
      }
    }
    return true;
  }

  void _onTap(Offset pos) {
    if (!ready || ended) return;
    if (!lotRect.contains(pos)) return;
    // 탭 위치와 차량 몸통(꼬리~머리 선분) 거리가 가장 가까운 차
    _Vehicle? hit;
    double best = cell * 0.6;
    for (final v in vehicles) {
      if (v.state != _VState.parked) continue;
      final cs = v.cells();
      final a = _cellCenter(cs.first), b = _cellCenter(cs.last);
      final d = _segDist(pos, a, b);
      if (d < best) { best = d; hit = v; }
    }
    if (hit == null) return;
    final v = hit;
    // 경로 확인
    int free = 0;
    bool blocked = false;
    final parkedCorners = <int>{
      for (final o in vehicles)
        if (o.state == _VState.parked && o != v) ...o.bodyCorners()
    };
    final path = v.path(), pc = v.pathCorners();
    for (int i = 0; i < path.length; i++) {
      if (v.diagonal && parkedCorners.contains(pc[i])) { blocked = true; break; }
      if (_occupant(path[i].x, path[i].y) != null) { blocked = true; break; }
      free++;
    }
    if (blocked) {
      v.bump = 0.0001;
      v.bumpDist = free + 0.25;
      return;
    }
    if (_reservedSlots >= slotCount) {
      _showToast('games.sandArt.slotsFull'.tr());
      v.bump = 0.0001;
      v.bumpDist = 0.25;
      return;
    }
    final s = slots.indexWhere((x) => x == null);
    if (s < 0 || s >= slotCount) return;
    slots[s] = v;
    v.slot = s;
    v.state = _VState.exiting;
    v.t = 0;
    v.exitDist = free + v.len.toDouble() + 0.5;
    v.dispatchNo = ++_dispatchCounter;
    setState(() {});
  }

  Offset _cellCenter(Point<int> p) =>
      Offset(lotRect.left + (p.x + 0.5) * cell, lotRect.top + (p.y + 0.5) * cell);

  static double _segDist(Offset p, Offset a, Offset b) {
    final ab = b - a;
    final l2 = ab.distanceSquared;
    final t = l2 == 0 ? 0.0 : (((p - a).dx * ab.dx + (p - a).dy * ab.dy) / l2).clamp(0.0, 1.0);
    return (p - (a + ab * t)).distance;
  }

  _Vehicle? _occupant(int x, int y) {
    for (final v in vehicles) {
      if (v.state != _VState.parked) continue;
      for (final p in v.cells()) {
        if (p.x == x && p.y == y) return v;
      }
    }
    return null;
  }

  void _showToast(String s) {
    toast = s;
    toastT = 1.5;
  }

  // ─── 좌표 계산 ─────────────────────────────────────────
  Offset _vehicleCenter(_Vehicle v) {
    final cs = v.cells();
    final cx = cs.map((p) => p.x).reduce((a, b) => a + b) / cs.length + 0.5;
    final cy = cs.map((p) => p.y).reduce((a, b) => a + b) / cs.length + 0.5;
    return Offset(lotRect.left + cx * cell, lotRect.top + cy * cell);
  }

  Offset _dirVec(int dir) => Offset(_dirs[dir].x.toDouble(), _dirs[dir].y.toDouble());

  /// 도로 위 트럭을 그릴 때의 칸 크기 - 주차장과 같은 크기 유지
  double get roadCell => cell;

  /// 도로 위 트럭 길이 (px)
  double truckLenPx(_Vehicle v) => v.len * roadCell * (v.size == 0 ? 0.78 : v.len >= 3 ? 0.82 : 1.0);

  /// 화면 양옆 밖으로 이어지는 숨은 도로 길이 (가장 긴 트럭보다 길게)
  double get roadMarginPx => roadCell * 3.2;

  /// 도로 한 바퀴 길이 (화면 폭 + 양옆 숨은 구간)
  double get roadLoopPx => roadRect.width + 2 * roadMarginPx;

  /// 도로 입구 (화면 왼쪽 바깥)
  double get roadEntryX => -roadMarginPx * 0.5;

  /// 가로 화면에서는 주차장이 오른쪽이라 도로가 오른쪽 → 왼쪽으로 흐름 (트럭이 그림 위를 가로지르지 않게)
  bool get roadRtl => landscape;

  /// 도로 위치 [u](입구에서부터 거리)의 화면 x 좌표
  double roadX(double u) => roadRtl ? roadRect.right - u : roadRect.left + u;

  /// 도로 위 트럭이 향하는 각도 (0 = 위쪽)
  double get roadAngle => roadRtl ? -pi / 2 : pi / 2;

  /// 도로 입구 (화면 끝, 트럭이 도로에 들어서는 곳)
  Offset get roadStart => Offset(roadX(0), roadRect.center.dy);

  Offset roadPos(_Vehicle v) => Offset(roadX(v.roadU), roadRect.center.dy);

  /// 원형 도로에서 [u] 자리에 [len] 길이 트럭이 들어갈 틈이 있는지
  bool _roadFree(double u, double len, _Vehicle self) {
    final loop = roadLoopPx;
    for (final o in vehicles) {
      if (o == self || o.queued) continue;
      if (o.state != _VState.inSlot && o.state != _VState.leaving) continue;
      var d = (o.roadU - u).abs() % loop;
      d = min(d, loop - d);
      if (d < (len + truckLenPx(o)) / 2 + 5) return false;
    }
    return true;
  }

  /// 주차장에서 나와 도로로 가는 속도 (초당 칸 수)
  static const double _driveSpeed = 12;

  /// 주차장을 빠져나온 곳에서 도로 입구(왼쪽 끝, 오른쪽을 향함)까지 가는 3차 베지어 곡선의 네 점.
  /// 출발할 때는 트럭이 향하던 방향, 도착할 때는 도로 방향(오른쪽)으로 자연스럽게 꺾임.
  (Offset, Offset, Offset, Offset) _drivePath(_Vehicle v) {
    final p0 = v.exitTo;
    final p3 = roadStart;
    final k = max(cell * 2, (p3 - p0).distance * 0.45);
    return (p0, p0 + _dirVec(v.dir) * k, p3 - Offset(roadRtl ? -k : k, 0), p3);
  }

  /// 곡선 위 [t] 위치와 진행 방향 각도 (0 = 위쪽, 시계방향)
  (Offset, double) _drivePos(_Vehicle v, double t) {
    final (p0, p1, p2, p3) = _drivePath(v);
    final u = 1 - t;
    final pos = p0 * (u * u * u) + p1 * (3 * u * u * t) + p2 * (3 * u * t * t) + p3 * (t * t * t);
    final d = (p1 - p0) * (3 * u * u) + (p2 - p1) * (6 * u * t) + (p3 - p2) * (3 * t * t);
    final a = d.distance < 1e-6 ? roadAngle : atan2(d.dx, -d.dy);
    return (pos, a);
  }

  /// 도로 위 트럭 이동 (원형 도로).
  /// - 앞 트럭과 간격을 유지 (너무 가까우면 멈춤)
  /// - 입구에서 기다리는 트럭이 있으면, 화면 밖에서 입구로 다가오는 트럭이 멈춰서 자리를 양보
  /// - 덜 찬 트럭은 오른쪽 끝을 지나 왼쪽에서 다시 들어오고, 가득 찬 트럭은 오른쪽 끝에서 떠남
  bool _moveRoad(double dt) {
    final loop = roadLoopPx;
    final road = [
      for (final v in vehicles)
        if ((v.state == _VState.inSlot && !v.queued) || v.state == _VState.leaving) v
    ];
    final waiting = [
      for (final v in vehicles)
        if (v.state == _VState.inSlot && v.queued) v
    ]..sort((a, b) => a.dispatchNo.compareTo(b.dispatchNo));
    // 도로 한 바퀴에 트럭이 꽉 차면 모두 멈추므로, 트럭 하나 이상 여유가 있을 때만 새 트럭이 들어감
    double occ = 0;
    for (final o in road) {
      occ += truckLenPx(o) + 12;
    }
    bool fits(_Vehicle w) => occ + truckLenPx(w) + 12 <= loop - roadCell * 2.5;
    // 입구가 비어 있으면 먼저 온 트럭부터 진입
    if (waiting.isNotEmpty && fits(waiting.first) && _roadFree(roadEntryX, truckLenPx(waiting.first), waiting.first)) {
      final w = waiting.removeAt(0);
      w.queued = false;
      w.roadU = roadEntryX;
      road.add(w);
      occ += truckLenPx(w) + 12;
    }
    final yieldTo = waiting.isNotEmpty && fits(waiting.first) ? waiting.first : null;
    if (road.isEmpty) return waiting.isNotEmpty;
    final step = loop / _lapSeconds * dt;
    final moves = <_Vehicle, double>{};
    for (final v in road) {
      double allowed = step;
      final lv = truckLenPx(v);
      for (final o in road) {
        if (o == v) continue;
        final d = (o.roadU - v.roadU) % loop; // 앞으로 o 까지 거리
        final need = (lv + truckLenPx(o)) / 2 + 6;
        if (d < loop / 2) allowed = min(allowed, d - need);
      }
      if (yieldTo != null) {
        // 입구 바로 뒤(화면 밖)에서 다가오는 트럭은 입구 앞에서 멈춤
        // (이미 입구 구간에 들어선 트럭은 그대로 지나가게 하고, 그 뒤에 충분히 떨어진 트럭만 멈춤)
        final dE = (roadEntryX - v.roadU) % loop;
        final need = (lv + truckLenPx(yieldTo)) / 2 + 6;
        if (dE >= need && dE < roadMarginPx * 1.5 + need) allowed = min(allowed, dE - need);
      }
      moves[v] = max(0.0, allowed);
    }
    for (final v in road) {
      v.roadU += moves[v]!;
      if (v.roadU > roadRect.width + roadMarginPx) {
        if (v.state == _VState.leaving) {
          slots[v.slot] = null; // 가득 찬 트럭은 떠남
          v.slot = -1;
          v.t = 1;
        } else {
          v.roadU -= loop; // 덜 찬 트럭은 왼쪽에서 다시 들어옴
        }
      }
    }
    return true;
  }

  /// 트럭 바로 위(그림판 맨 아래)에 있는 열들 중 트럭 색 모래가 맨 아래인 열
  int _pickUnderTruck(_Vehicle v) {
    final pw = canvasRect.width / gw;
    final cx = roadX(v.roadU);
    final half = truckLenPx(v) / 2;
    if (cx + half < canvasRect.left || cx - half > canvasRect.right) return -1; // 그림판 밖
    final c0 = max(0, ((cx - half - canvasRect.left) / pw).floor());
    final c1 = min(gw - 1, ((cx + half - canvasRect.left) / pw).floor());
    final opts = <int>[];
    for (int c = c0; c <= c1; c++) {
      final col = board.cols[c];
      if (col.isNotEmpty && groupOf[col.last] == v.color) opts.add(c);
    }
    return opts.isEmpty ? -1 : opts[_rng.nextInt(opts.length)];
  }

  Rect _pixRect(int r, int c) {
    final pw = canvasRect.width / gw, ph = canvasRect.height / gh;
    return Rect.fromLTWH(canvasRect.left + c * pw, canvasRect.top + r * ph, pw, ph);
  }

  // ─── 게임 루프 ─────────────────────────────────────────
  void _tick(Duration now) {
    final dt = _last == Duration.zero ? 0.016 : min((now - _last).inMicroseconds / 1e6, 0.05);
    _last = now;
    if (!ready || cell == 0) return;
    bool changed = false;

    if (toastT > 0) { toastT -= dt; changed = true; if (toastT <= 0) toast = null; }

    for (final v in vehicles) {
      if (v.bump > 0) {
        v.bump += dt / 0.35;
        if (v.bump >= 1) v.bump = 0;
        changed = true;
      }
      switch (v.state) {
        case _VState.exiting:
          if (v.t == 0) v.exitFrom = _vehicleCenter(v);
          v.t += dt * _driveSpeed / v.exitDist;
          if (v.t >= 1) {
            v.exitTo = v.exitFrom + _dirVec(v.dir) * v.exitDist * cell;
            v.state = _VState.toSlot;
            v.t = 0;
            // 곡선 길이 (대략: 직선거리와 조절점 경로의 평균)
            final (p0, p1, p2, p3) = _drivePath(v);
            v.pathLen = ((p3 - p0).distance + (p1 - p0).distance + (p2 - p1).distance + (p3 - p2).distance) / 2;
          }
          changed = true;
          break;
        case _VState.toSlot:
          // 같은 속도로 곡선을 따라 달려 도로 입구로 (가상 검증에서는 곡선 길이 없이 0.4초)
          v.t += v.pathLen > 0 ? dt * _driveSpeed * cell / v.pathLen : dt / 0.4;
          if (v.t >= 1) {
            v.t = 1;
            v.state = _VState.inSlot;
            v.pourTimer = 0;
            v.roadU = roadEntryX;
            v.queued = true; // 입구에 틈이 생기면 도로로 들어감
          }
          changed = true;
          break;
        case _VState.inSlot:
          if (v.queued) break; // 입구에서 차례를 기다림 (_moveRoad 에서 진입)
          changed = true;
          if (v.remaining > 0 && _myTurnToLoad(v)) {
            v.pourTimer -= dt;
            while (v.pourTimer <= 0 && v.remaining > 0) {
              final c = _pickUnderTruck(v);
              if (c >= 0) {
                final grainColor = board.cols[c].last; // 날아가는 모래는 그림 색 그대로
                board.take(c);
                colOff[c] += 1;
                taken++;
                v.remaining--;
                // 날아가는 모래 효과는 일정 개수까지만 (모래가 많아도 가볍게)
                if (grains.length < 260) {
                  v.inFlight++;
                  final pr = _pixRect(gh - 1, c);
                  grains.add(_Grain(grainColor, pr.center, v, _rng.nextDouble() - 0.5));
                }
                v.pourTimer += 1.0 / carCap; // 아래에 실을 모래가 계속 있으면 약 1초에 가득
                changed = true;
              } else {
                v.pourTimer = 0; // 지금 위치엔 실을 모래가 없음 - 이동하면서 다시 확인
                break;
              }
            }
          } else if (v.remaining == 0 && v.inFlight == 0) {
            v.state = _VState.leaving; // 가득 참 - 도로 끝까지 가서 떠남
            v.t = 0;
          }
          break;
        case _VState.leaving:
          changed = true; // 도로 끝까지 가면 _moveRoad 에서 떠남
          break;
        case _VState.parked:
          break;
      }
    }
    if (_moveRoad(dt)) changed = true;
    vehicles.removeWhere((v) => v.state == _VState.leaving && v.t >= 1);

    for (int c = 0; c < colOff.length; c++) {
      if (colOff[c] > 0) {
        // 모래가 아래로 흘러내림 (쌓인 만큼 빠르게)
        colOff[c] = max(0.0, colOff[c] - dt * (30 + colOff[c] * 8));
        changed = true;
      }
    }
    for (final g in grains) {
      g.t += dt / 0.3;
      if (g.t >= 1) g.owner.inFlight--;
    }
    if (grains.isNotEmpty) {
      grains.removeWhere((g) => g.t >= 1);
      changed = true;
    }

    if (!ended) _checkEnd();
    if (changed && mounted) setState(() {});
  }

  void _checkEnd() {
    if (taken >= totalGrains && grains.isEmpty) {
      ended = true;
      if (simulation) return;
      level++;
      _saveLevel();
      Future.delayed(const Duration(milliseconds: 500), () { if (mounted) _showClear(); });
      return;
    }
    // 막힘: 도로가 가득 + 날아가는 모래 없음 + 도로 위 어떤 트럭도 실을 모래가 그림판 맨 아래에 없음
    // (도로를 계속 돌기 때문에 맨 아래 어딘가에 자기 색이 있으면 언젠가 실을 수 있음)
    if (_reservedSlots < slotCount || grains.isNotEmpty) return;
    for (final v in slots.take(slotCount)) {
      if (v == null || v.state != _VState.inSlot) return;
      if (v.remaining == 0) return;
      if (board.has(v.color)) return;
    }
    ended = true;
    if (simulation) return;
    Future.delayed(const Duration(milliseconds: 300), () { if (mounted) _showStuck(); });
  }

  // ─── 다이얼로그 ────────────────────────────────────────
  void _showClear() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('games.sandArt.levelClear'.tr(), textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFE08A1E))),
        content: Text('games.sandArt.levelValue'.tr(namedArgs: {'level': '${level - 1}'}),
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 18)),
        actions: [
          TextButton(
            onPressed: () { Navigator.pop(c); Navigator.pop(context); },
            child: Text('app.close'.tr()),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE08A1E), foregroundColor: Colors.white),
            onPressed: () { Navigator.pop(c); _prepareLevel(); },
            child: Text('games.sandArt.nextLevel'.tr()),
          ),
        ],
      ),
    );
  }

  void _showStuck() {
    final canAdd = slotCount < _maxSlots;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text('games.sandArt.stuckTitle'.tr(), textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.redAccent)),
        content: Text(canAdd ? 'games.sandArt.stuckMessage'.tr() : 'games.sandArt.stuckNoSlot'.tr(),
            textAlign: TextAlign.center),
        actions: [
          TextButton(
            onPressed: () { Navigator.pop(c); _prepareLevel(); },
            child: Text('common.tryAgain'.tr()),
          ),
          if (canAdd)
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFE08A1E), foregroundColor: Colors.white),
              onPressed: () { Navigator.pop(c); _watchAdForSlot(); },
              child: Text('games.sandArt.addSlot'.tr()),
            ),
        ],
      ),
    );
  }

  void _showAddSlotDialog() {
    if (slotCount >= _maxSlots) {
      _showToast('games.sandArt.maxSlots'.tr());
      return;
    }
    showDialog(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('games.sandArt.addSlot'.tr()),
        content: Text('games.sandArt.addSlotMessage'.tr()),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text('app.cancel'.tr())),
          ElevatedButton(
            onPressed: () { Navigator.pop(c); _watchAdForSlot(); },
            child: Text('games.sandArt.watchAd'.tr()),
          ),
        ],
      ),
    );
  }

  Future<void> _watchAdForSlot() async {
    final adService = AdService();
    if (!adService.isAdLoaded) {
      // 광고가 아직 준비 안 됐으면 바로 주지 않고 최대 10초 기다림 (네트워크가 없으면 그때 무료로)
      adService.loadRewardedAd();
      bool open = true;
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          content: Row(children: [
            const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 3)),
            const SizedBox(width: 16),
            Expanded(child: Text('common.adLoading'.tr())),
          ]),
        ),
      ).then((_) => open = false);
      for (int i = 0; i < 50 && !adService.isAdLoaded && mounted; i++) {
        await Future.delayed(const Duration(milliseconds: 200));
      }
      if (!mounted) return;
      if (open) Navigator.of(context).pop();
    }
    bool granted = false;
    void grant() {
      if (granted || !mounted) return;
      granted = true;
      setState(() {
        slotCount = min(slotCount + 1, _maxSlots);
        ended = false;
      });
    }
    final result = await adService.showRewardedAd(
      onUserEarnedReward: (ad, reward) => grant(),
    );
    if (!result && mounted) {
      grant();
      adService.loadRewardedAd();
    }
  }

  // ─── 빌드 ─────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final total = gw * gh;
    final pct = total == 0 ? 0 : (taken * 100 / total).floor();
    return Scaffold(
      backgroundColor: const Color(0xFFF6E3C4),
      body: SafeArea(
        child: Column(children: [
          SizedBox(
            height: 48,
            child: Row(children: [
              IconButton(
                icon: const Icon(Icons.arrow_back, color: Color(0xFF6B4A2B)),
                onPressed: () => Navigator.pop(context),
              ),
              Expanded(
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Text('games.sandArt.levelValue'.tr(namedArgs: {'level': '$level'}),
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: Color(0xFF6B4A2B))),
                  if (artTitle.isNotEmpty)
                    Text(artTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 11, color: Color(0xFF8B6A4B))),
                ]),
              ),
              SizedBox(
                width: 48,
                child: Text('$pct%', textAlign: TextAlign.center,
                    style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF6B4A2B))),
              ),
            ]),
          ),
          Expanded(
            child: LayoutBuilder(builder: (ctx, cons) {
              _computeLayout(cons.maxWidth, cons.maxHeight);
              return Stack(children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => _onTap(d.localPosition),
                  child: CustomPaint(
                    size: Size(cons.maxWidth, cons.maxHeight),
                    painter: _Painter(this),
                  ),
                ),
                // 대기칸 카운터 + 추가 버튼
                Positioned(
                  left: landscape ? lotRect.left : 0,
                  width: landscape ? lotRect.width : cons.maxWidth,
                  top: landscape ? lotRect.top - 38 : roadRect.bottom + 4,
                  child: Center(
                    child: GestureDetector(
                      onTap: _showAddSlotDialog,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 3, offset: Offset(0, 2))],
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Text('$_reservedSlots/$slotCount',
                              style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16, color: Color(0xFF555566))),
                          const SizedBox(width: 6),
                          Icon(Icons.add_circle,
                              color: slotCount < _maxSlots ? Colors.green : Colors.grey, size: 22),
                        ]),
                      ),
                    ),
                  ),
                ),
                if (preparing)
                  Positioned.fill(
                    child: Container(
                      color: Colors.black.withValues(alpha: 0.25),
                      alignment: Alignment.center,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                        decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.7), borderRadius: BorderRadius.circular(20)),
                        child: Text('games.sandArt.preparing'.tr(),
                            style: const TextStyle(color: Colors.white, fontSize: 15)),
                      ),
                    ),
                  ),
                if (toast != null)
                  Positioned(
                    left: landscape ? lotRect.left : 0,
                    width: landscape ? lotRect.width : cons.maxWidth,
                    top: lotRect.top + lotRect.height / 2 - 20,
                    child: IgnorePointer(
                      child: Center(
                        child: Opacity(
                          opacity: toastT.clamp(0.0, 1.0),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                            decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.75), borderRadius: BorderRadius.circular(20)),
                            child: Text(toast!, style: const TextStyle(color: Colors.white, fontSize: 15)),
                          ),
                        ),
                      ),
                    ),
                  ),
              ]);
            }),
          ),
        ]),
      ),
    );
  }

  /// 주차장 칸은 26px 고정(좁은 화면만 축소), 세로 칸 수는 화면 높이에 맞춤, 남는 공간은 그림판
  Size? _layoutSize; // 마지막 화면 크기 (레벨이 바뀌면 새 그림 비율로 다시 계산)

  bool landscape = false; // 가로 화면: 왼쪽 그림+도로, 오른쪽 주차장

  void _computeLayout(double w, double h) {
    _layoutSize = Size(w, h);
    landscape = w > h * 1.25 && w >= 480;
    if (landscape) {
      _computeLandscape(w, h);
      return;
    }
    const pad = 8.0, top = 10.0, gapRoad = 12.0, gapLot = 30.0;
    contentW = min(w, 520.0);
    final roadH = max(48.0, min(h * 0.085, 56.0)); // 주차장 크기 트럭 + 채운 비율 글자가 들어가도록
    final fixed = top + gapRoad + roadH + gapLot + pad;
    // 1) 이 화면에 맞는 세로 칸 수 (그림판에 최소 38% 높이를 남김)
    final cellW = min(_cellPx, (contentW - 16) / _lotCols);
    final lotAvail = h - fixed - h * 0.38;
    final rows = (lotAvail / cellW).floor().clamp(_minLotRows, _maxLotRows);
    final prev = fitRows;
    fitRows = rows;
    if (pendingStart && prev == 0) {
      pendingStart = false;
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _prepareLevel(); });
    }
    // 2) 현재 레벨의 주차장 크기로 칸 크기 결정
    cell = min(cellW, max(10.0, (h - fixed - h * 0.3) / _lotRows));
    final lotH = cell * _lotRows;
    // 3) 남은 높이는 모두 그림판 (그림 원래 비율 유지)
    final aspect = gh == 0 ? 4 / 3 : gw / gh;
    final canvasMaxH = h - fixed - lotH - 6;
    double cw = contentW - 20;
    double ch = cw / aspect;
    if (ch > canvasMaxH) { ch = canvasMaxH; cw = ch * aspect; }
    canvasRect = Rect.fromLTWH((w - cw) / 2, top, cw, ch);
    roadRect = Rect.fromLTWH(0, canvasRect.bottom + gapRoad, w, roadH);
    final lotTop = roadRect.bottom + gapLot;
    lotRect = Rect.fromLTWH((w - cell * _lotCols) / 2, lotTop, cell * _lotCols, lotH);
  }

  /// 가로 화면: 오른쪽에 주차장(위에 대기칸 표시), 왼쪽에 그림판과 그 아래 도로
  void _computeLandscape(double w, double h) {
    const pad = 8.0, gapRoad = 12.0, counterH = 34.0, gapMid = 20.0;
    // 1) 주차장: 세로 칸 수는 기본 칸 크기로 정하고, 칸은 화면 높이에 맞춰 크게 (최대 48px, 폭은 화면의 42% 이내)
    final cellW = min(48.0, (w * 0.42) / _lotCols);
    final rows = ((h - counterH - pad * 2) / min(_cellPx, cellW)).floor().clamp(_minLotRows, _maxLotRows);
    final prev = fitRows;
    fitRows = rows;
    if (pendingStart && prev == 0) {
      pendingStart = false;
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _prepareLevel(); });
    }
    cell = min(cellW, max(10.0, (h - counterH - pad * 2) / _lotRows));
    final lotW = cell * _lotCols, lotH = cell * _lotRows;
    final lotLeft = w - pad - lotW;
    final lotTop = counterH + pad + max(0.0, (h - counterH - pad * 2 - lotH) / 2);
    lotRect = Rect.fromLTWH(lotLeft, lotTop, lotW, lotH);
    contentW = lotW;
    // 2) 왼쪽: 그림판 + 도로 (도로는 왼쪽 영역 폭 전체)
    final leftW = lotLeft - gapMid;
    // 도로 트럭도 주차장 트럭 크기라 도로 높이를 칸 크기에 맞춤 (트럭 + 채운 비율 글자)
    final roadH = max(48.0, cell * 0.8 + 30);
    final aspect = gh == 0 ? 4 / 3 : gw / gh;
    final canvasMaxH = h - pad * 2 - 6 - gapRoad - roadH;
    double cw = leftW - 24;
    double ch = cw / aspect;
    if (ch > canvasMaxH) { ch = canvasMaxH; cw = ch * aspect; }
    final top = pad + 6 + max(0.0, (canvasMaxH - ch) / 2);
    canvasRect = Rect.fromLTWH((leftW - cw) / 2, top, cw, ch);
    roadRect = Rect.fromLTWH(0, canvasRect.bottom + gapRoad, leftW, roadH);
  }

}

// ─── 페인터 ─────────────────────────────────────────────
class _Painter extends CustomPainter {
  final _SandArtScreenState s;
  _Painter(this.s);

  @override
  void paint(Canvas canvas, Size size) {
    if (!s.ready) return;
    _drawCanvas(canvas);
    _drawRoad(canvas, size);
    _drawLot(canvas);
    for (final v in s.vehicles) {
      if (v.state == _VState.parked) _drawParked(canvas, v);
    }
    for (final v in s.vehicles) {
      if (v.state != _VState.parked) _drawMoving(canvas, v);
    }
    _drawGrains(canvas);
  }

  void _drawCanvas(Canvas canvas) {
    final r = s.canvasRect;
    // 나무 액자
    final frame = RRect.fromRectAndRadius(r.inflate(6), const Radius.circular(10));
    canvas.drawRRect(frame.shift(const Offset(0, 4)), Paint()..color = Colors.black.withValues(alpha: 0.18));
    canvas.drawRRect(frame, Paint()..color = const Color(0xFFFFF4E0));
    canvas.drawRRect(frame, Paint()
      ..color = const Color(0xFFD9B98C)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3);
    canvas.drawRect(r, Paint()..color = const Color(0xFFE9E4DA));
    canvas.save();
    canvas.clipRect(r);
    final p = Paint();
    final ph = r.height / s.gh;
    final pw = r.width / s.gw;
    final beads = s.beadImg != null && s.glossImg != null && s.paletteArgb.length == s.palette.length;
    final view = s.viewCols();
    // 1) 바탕: 같은 색 구간을 한 번에 (구슬 사이 틈은 조금 어두운 같은 색)
    for (int x = 0; x < s.gw; x++) {
      final col = view[x]; // 위→아래, 마지막이 맨 아래
      final n = col.length;
      if (n == 0) continue;
      final off = s.colOff[x] * ph;
      final left = r.left + x * pw;
      int j = 0;
      while (j < n) {
        int k = j;
        while (k + 1 < n && col[k + 1] == col[j]) {
          k++;
        }
        final top = r.top + (s.gh - n + j) * ph - off;
        final bottom = r.top + (s.gh - n + k + 1) * ph - off;
        final c = s.palette[col[j]];
        p.color = beads ? Color.lerp(c, Colors.black, 0.45)! : c;
        canvas.drawRect(Rect.fromLTRB(left - 0.3, top - 0.3, left + pw + 0.3, bottom + 0.3), p);
        j = k + 1;
      }
    }
    // 2) 입체 구슬: 구슬 이미지 하나를 색만 바꿔 모든 알갱이 위치에 한 번에 찍음
    if (beads) {
      int total = 0;
      for (final col in view) {
        total += col.length;
      }
      if (total > 0) {
        final xf = Float32List(total * 4), rc = Float32List(total * 4);
        final colors = Int32List(total);
        final size = min(pw, ph) * 1.04;
        final scale = size / _SandArtScreenState.beadSprite;
        int i = 0;
        for (int x = 0; x < s.gw; x++) {
          final col = view[x];
          final n = col.length;
          final off = s.colOff[x] * ph;
          final tx = r.left + x * pw + (pw - size) / 2;
          for (int j = 0; j < n; j++) {
            final ty = r.top + (s.gh - n + j) * ph - off + (ph - size) / 2;
            xf[i * 4] = scale;
            xf[i * 4 + 1] = 0;
            xf[i * 4 + 2] = tx;
            xf[i * 4 + 3] = ty;
            rc[i * 4] = 0;
            rc[i * 4 + 1] = 0;
            rc[i * 4 + 2] = _SandArtScreenState.beadSprite;
            rc[i * 4 + 3] = _SandArtScreenState.beadSprite;
            colors[i] = s.paletteArgb[col[j]];
            i++;
          }
        }
        final ap = Paint()..filterQuality = FilterQuality.medium;
        canvas.drawRawAtlas(s.beadImg!, xf, rc, colors, BlendMode.modulate, null, ap);
        canvas.drawRawAtlas(s.glossImg!, xf, rc, null, null, null, ap);
      }
    }
    canvas.restore();
  }

  void _drawRoad(Canvas canvas, Size size) {
    final r = s.roadRect;
    canvas.drawRect(r, Paint()..color = const Color(0xFFB9B6C4));
    canvas.drawRect(Rect.fromLTWH(r.left, r.top, r.width, 3), Paint()..color = const Color(0xFF9A97A6));
    canvas.drawRect(Rect.fromLTWH(r.left, r.bottom - 3, r.width, 3), Paint()..color = const Color(0xFF9A97A6));
    // 가운데 점선 (트럭이 달리는 방향 느낌)
    final dash = Paint()
      ..color = Colors.white.withValues(alpha: 0.7)
      ..strokeWidth = 2;
    for (double x = r.left + 6; x < r.right; x += 26) {
      canvas.drawLine(Offset(x, r.center.dy + s.roadCell * 0.55), Offset(min(x + 12, r.right), r.center.dy + s.roadCell * 0.55), dash);
    }
  }

  void _drawLot(Canvas canvas) {
    final r = s.lotRect.inflate(6);
    canvas.drawRRect(RRect.fromRectAndRadius(r, const Radius.circular(16)), Paint()..color = const Color(0xFFD8D5E0));
    final line = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..strokeWidth = 1;
    for (int i = 1; i < _lotCols; i++) {
      final x = s.lotRect.left + i * s.cell;
      canvas.drawLine(Offset(x, s.lotRect.top), Offset(x, s.lotRect.bottom), line);
    }
    for (int i = 1; i < _lotRows; i++) {
      final y = s.lotRect.top + i * s.cell;
      canvas.drawLine(Offset(s.lotRect.left, y), Offset(s.lotRect.right, y), line);
    }
  }

  void _drawParked(Canvas canvas, _Vehicle v) {
    var c = s._vehicleCenter(v);
    if (v.bump > 0) {
      final k = sin(v.bump * pi);
      c += s._dirVec(v.dir) * (v.bumpDist * s.cell * k);
    }
    _drawVehicle(canvas, c, v.angle, v.len, v.color, s.cell, 1, lenScale: v.diagonal ? sqrt2 : 1, small: v.size == 0);
  }

  void _drawMoving(Canvas canvas, _Vehicle v) {
    switch (v.state) {
      case _VState.exiting:
        final from = v.t == 0 ? s._vehicleCenter(v) : v.exitFrom;
        // 처음에만 살짝 가속하고 그 뒤로는 일정한 속도 (곡선 구간과 속도가 이어지게)
        final tt = v.t.clamp(0.0, 1.0);
        final e = tt < 0.25 ? tt * tt * 2 : tt - 0.125 + 0.125 * (tt - 0.25) / 0.75;
        final c = from + s._dirVec(v.dir) * (v.exitDist * s.cell * e);
        _drawVehicle(canvas, c, v.angle, v.len, v.color, s.cell, 1, lenScale: v.diagonal ? sqrt2 : 1, small: v.size == 0);
        break;
      case _VState.toSlot:
        // 곡선 도로를 따라 앞으로 달려 도로 입구로 (진행 방향으로 차체가 돌아감)
        final t = v.t.clamp(0.0, 1.0);
        final (c, a) = s._drivePos(v, t);
        _drawVehicle(canvas, c, a, v.len, v.color, s.cell, 1, lenScale: v.diagonal ? sqrt2 + (1 - sqrt2) * t : 1, small: v.size == 0);
        break;
      case _VState.inSlot:
      case _VState.leaving:
        if (!v.queued) {
          // 도로 양끝 밖(숨은 구간)의 트럭은 그리지 않음 (가로 화면에서 주차장과 겹치지 않게)
          canvas.save();
          canvas.clipRect(Rect.fromLTRB(s.roadRect.left, s.roadRect.top - s.roadCell * 2,
              s.roadRect.right, s.roadRect.bottom + s.roadCell));
          _drawRoadVehicle(canvas, v);
          canvas.restore();
        }
        break;
      default:
        break;
    }
  }

  /// 도로 위 트럭: 오른쪽을 향해 달리고, 채운 비율(%)을 표시
  void _drawRoadVehicle(Canvas canvas, _Vehicle v) {
    final c = s.roadPos(v);
    final load = v.capacity == 0 ? 1.0 : (v.capacity - v.remaining) / v.capacity;
    _drawVehicle(canvas, c, s.roadAngle, v.len, v.color, s.roadCell, 1, small: v.size == 0, load: load);
    final tp = TextPainter(
      text: TextSpan(
        text: '${(load * 100).floor()}%',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w900,
          shadows: [Shadow(color: Colors.black87, blurRadius: 3)],
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    tp.paint(canvas, c + Offset(-tp.width / 2, s.roadCell * 0.38));
  }


  /// 위에서 본 트럭을 (c) 중심, 위쪽 방향으로 그린 뒤 회전 (모두 벡터 도형).
  /// 앞 범퍼 · 캡(앞유리) · 짐칸 · 바퀴 · 테두리 있는 큰 화살표.
  /// len 2 = 중형 트럭, 3 = 대형 트럭. [lenScale]: 대각선 트럭은 √2배 길게.
  void _drawVehicle(Canvas canvas, Offset c, double angle, int len, int color, double cellSz, double alpha,
      {double load = 0, double lenScale = 1, bool small = false}) {
    // 대각선 트럭은 자기 칸 안에만 그려지도록 (끝이 옆 대각선 칸으로 튀어나가 다른 트럭과 겹치지 않게):
    // 가로세로 길이 = len칸 - 0.28,  대각선 길이 = 가로세로 길이 × 1.05
    final dt = ((lenScale - 1) / (sqrt2 - 1)).clamp(0.0, 1.0); // 0 = 가로세로, 1 = 대각선
    final w = cellSz * (0.66 - 0.1 * dt);
    final hStraight = cellSz * len - cellSz * 0.28;
    // 대각선이어도 가로·세로 트럭과 거의 같은 길이로 (너무 길어 보이지 않게)
    final hDiag = hStraight * 1.05;
    // 소형 트럭은 2칸을 차지하지만 짧게 (약 1.6칸), 대형 트럭은 3칸을 차지하지만 짧게 (약 2.4칸)
    final h = (hStraight + (hDiag - hStraight) * dt) * (small ? 0.78 : len >= 3 ? 0.82 : 1.0);
    final base = s.truckColors[color];
    final dark = Color.lerp(base, Colors.black, 0.35)!;
    final shade = Color.lerp(base, Colors.black, 0.16)!;
    final light = Color.lerp(base, Colors.white, 0.28)!;
    final outline = Color.lerp(base, Colors.black, 0.55)!;
    Color al(Color x) => x.withValues(alpha: x.a * alpha);
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(angle);
    final top = -h / 2, bottom = h / 2;
    final cab = h * (len == 2 ? 0.34 : 0.25); // 캡 길이
    final rr = w * 0.2;
    final lw = max(0.8, cellSz * 0.035); // 테두리 두께
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = lw
      ..color = al(outline);
    // 좌우로 어두운-밝은-어두운 그라데이션 (둥근 차체 느낌)
    Paint bodyPaint(Rect r, Color mid) => Paint()
      ..shader = LinearGradient(colors: [al(shade), al(mid), al(mid), al(shade)], stops: const [0, 0.3, 0.7, 1])
          .createShader(r);

    // 그림자
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(-w / 2, top + 2, w / 2, bottom + 3), Radius.circular(rr)),
        Paint()..color = al(Colors.black.withValues(alpha: 0.22)));

    // 바퀴 (차체 양옆으로 살짝 튀어나옴)
    final tw = w * 0.17, th = cellSz * 0.3;
    final tire = Paint()..color = al(const Color(0xFF26262C));
    final hub = Paint()..color = al(const Color(0xFF5A5A66));
    // 바퀴 축: 소형·중형 2개, 대형 3개
    final axles = <double>[top + cab * 0.62, bottom - cellSz * 0.32, if (len >= 3) bottom - cellSz * 0.7];
    for (final ay in axles) {
      for (final sx in [-1.0, 1.0]) {
        final x0 = sx < 0 ? -w / 2 - tw * 0.45 : w / 2 - tw * 0.55;
        final t = RRect.fromRectAndRadius(Rect.fromLTWH(x0, ay - th / 2, tw, th), Radius.circular(tw * 0.45));
        canvas.drawRRect(t, tire);
        canvas.drawRRect(
            RRect.fromRectAndRadius(Rect.fromLTWH(x0 + tw * 0.3, ay - th * 0.3, tw * 0.4, th * 0.6), Radius.circular(tw * 0.2)),
            hub);
      }
    }

    // 짐칸
    final box = Rect.fromLTRB(-w / 2, top + cab + w * 0.04, w / 2, bottom);
    final boxR = RRect.fromRectAndRadius(box, Radius.circular(rr));
    canvas.drawRRect(boxR.shift(Offset(0, lw)), Paint()..color = al(dark)); // 아래쪽 두께
    // 짐칸 테두리는 조금 어둡게, 가장 넓은 덮개는 트럭 색 그대로 (모래 색과 같아 보이게 - 예전엔 흰색을 섞어
    // 검은 트럭이 회갈색으로 보였음)
    canvas.drawRRect(boxR, bodyPaint(box, shade));
    final lid = box.deflate(w * 0.09);
    canvas.drawRRect(RRect.fromRectAndRadius(lid, Radius.circular(rr * 0.7)), bodyPaint(lid, base));
    // 실은 모래 (대기칸에서 뒤쪽부터 차오름)
    if (load > 0) {
      final lh = lid.height * load.clamp(0.0, 1.0);
      canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTRB(lid.left, lid.bottom - lh, lid.right, lid.bottom), Radius.circular(rr * 0.7)),
          Paint()..color = al(Color.lerp(base, Colors.black, 0.2)!));
    }
    canvas.drawRRect(boxR, stroke);

    // 앞 범퍼 (회색)
    final bumper = Rect.fromLTRB(-w * 0.42, top - w * 0.05, w * 0.42, top + w * 0.12);
    canvas.drawRRect(RRect.fromRectAndRadius(bumper, Radius.circular(w * 0.08)), Paint()..color = al(const Color(0xFFB8BCC6)));
    canvas.drawRRect(RRect.fromRectAndRadius(bumper, Radius.circular(w * 0.08)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = lw * 0.8
          ..color = al(const Color(0xFF7A7E88)));
    // 캡
    final cabRect = Rect.fromLTRB(-w * 0.47, top + w * 0.04, w * 0.47, top + cab);
    final cabR = RRect.fromRectAndCorners(cabRect,
        topLeft: Radius.circular(rr * 1.3), topRight: Radius.circular(rr * 1.3),
        bottomLeft: Radius.circular(rr * 0.5), bottomRight: Radius.circular(rr * 0.5));
    canvas.drawRRect(cabR, bodyPaint(cabRect, base));
    canvas.drawRRect(cabR, stroke);
    // 앞유리 (사다리꼴, 파란 그라데이션 + 반사광)
    final gy0 = top + cab * 0.14, gy1 = top + cab * 0.46;
    final glass = Path()
      ..moveTo(-w * 0.34, gy0)
      ..lineTo(w * 0.34, gy0)
      ..lineTo(w * 0.27, gy1)
      ..lineTo(-w * 0.27, gy1)
      ..close();
    canvas.drawPath(
        glass,
        Paint()
          ..shader = const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                  colors: [Color(0xFF8FD3FF), Color(0xFF2F7FD0)])
              .createShader(Rect.fromLTRB(-w * 0.34, gy0, w * 0.34, gy1))
          ..color = al(Colors.white));
    canvas.drawLine(Offset(-w * 0.18, gy0 + (gy1 - gy0) * 0.25), Offset(w * 0.05, gy0 + (gy1 - gy0) * 0.25),
        Paint()
          ..color = al(Colors.white.withValues(alpha: 0.7))
          ..strokeWidth = max(0.6, (gy1 - gy0) * 0.14)
          ..strokeCap = StrokeCap.round);
    // 캡 지붕 (밝은 판)
    canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTRB(-w * 0.3, gy1 + cab * 0.08, w * 0.3, top + cab - cab * 0.1), Radius.circular(rr * 0.5)),
        Paint()..color = al(light.withValues(alpha: 0.7)));

    // 화살표 (짐칸 위, 진행 방향) - 흰색 + 진한 테두리라 밝은 트럭에서도 잘 보임
    final cx = 0.0, cy = (box.top + box.bottom) / 2;
    final a = min(w * 0.36, box.height * 0.32);
    final arrow = Path()
      ..moveTo(cx, cy - a * 1.15)
      ..lineTo(cx + a * 0.95, cy - a * 0.15)
      ..lineTo(cx + a * 0.38, cy - a * 0.15)
      ..lineTo(cx + a * 0.38, cy + a)
      ..lineTo(cx - a * 0.38, cy + a)
      ..lineTo(cx - a * 0.38, cy - a * 0.15)
      ..lineTo(cx - a * 0.95, cy - a * 0.15)
      ..close();
    canvas.drawPath(arrow, Paint()..color = al(Colors.white));
    canvas.drawPath(
        arrow,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = lw * 1.1
          ..color = al(outline));
    canvas.restore();
  }

  void _drawGrains(Canvas canvas) {
    final p = Paint();
    for (final g in s.grains) {
      if (g.owner.slot < 0) continue;
      // 그림판 맨 아래에서 바로 아래 지나가는 트럭으로 떨어짐
      final to = s.roadPos(g.owner) + Offset(g.jitter * 8, 0);
      final t = g.t;
      final mid = Offset((g.from.dx + to.dx) / 2 + g.jitter * 6, (g.from.dy + to.dy) / 2);
      // 2차 베지어
      final a = Offset.lerp(g.from, mid, t)!;
      final b = Offset.lerp(mid, to, t)!;
      final pos = Offset.lerp(a, b, t)!;
      p.color = s.palette[g.color];
      final sz = max(2.5, s.canvasRect.width / s.gw * 0.8);
      canvas.drawRect(Rect.fromCenter(center: pos, width: sz, height: sz), p);
    }
  }

  @override
  bool shouldRepaint(covariant _Painter oldDelegate) => true;
}
