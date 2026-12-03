import 'dart:math' as math;
import 'dart:typed_data';

/// Groups a GPU run's entries into parts by their rectangles.
///
/// Entries whose rectangles overlap share a part, and so do chains of such
/// entries, so entries in different parts never touch. A part's rectangle is
/// the union of its entries' rectangles. A new entry joins every part its
/// rectangle overlaps, then every part that the grown rectangle overlaps.
///
/// A sweep over the entries' left edges compares each entry only with the
/// parts still open at that edge, and union-find tracks which parts were
/// joined. The open parts all span the sweep's edge and don't overlap, so
/// their top-to-bottom ranges don't either: kept in order of their tops,
/// the parts that an entry overlaps are those whose ranges overlap its own,
/// next to each other, found by binary search. Finished parts may still
/// overlap later ones. That's harmless, because each part's rectangle in the
/// atlas holds only its own entries.
///
/// Overlapping parts can add up to more area than their bounding box, as
/// when a run's entries spread over the viewport. The entries then become one
/// part, that box. It takes no more of the atlas, and it packs into a smaller
/// page than the parts would side by side on the page's shelves (rows).
class AtlasParts() {
  // Indexed by an entry's position in the sorted ids: its union-find parent
  // and, after the parts are added, the part index of a root entry.
  Int32List _parents = Int32List(256);
  Int32List _parts = Int32List(256);

  // Indexed by the position k in the sorted ids of the entry that began a
  // part: the part's rectangle, 4 ints (lx, ly, ux, uy), and whether it was
  // joined into a later part.
  Int32List _rects = Int32List(4 * 256);
  Uint8List _joined = Uint8List(256);

  // The open parts, by k: in order of their tops, and a min-heap by their
  // right edges. The heap may still hold joined parts, skipped when popped.
  Int32List _open = Int32List(256);
  Int32List _heap = Int32List(256);

  // The parts finished at one entry's left edge, by k.
  final List<int> _finishing = [];

  // The finished parts, 5 ints each: the rectangle, then k.
  final List<int> _done = [];

  /// Groups the entries [ids] into parts.
  ///
  /// [rects] holds each entry's rectangle by id, 4 ints each: lx, ly, ux, uy.
  /// No rectangle may be empty. This sorts [ids] in place by left edge. It
  /// passes each part's rectangle to [addPart], which returns the part's
  /// index, then each entry's id and part index to [setPart].
  void group(
    Int32List rects,
    List<int> ids,
    int Function(int lx, int ly, int ux, int uy) addPart,
    void Function(int id, int part) setPart,
  ) {
    final n = ids.length;
    if (n == 0) {
      return;
    }
    ids.sort((a, b) => rects[4 * a] - rects[4 * b]);
    if (n > _parents.length) {
      _parents = Int32List(n * 2);
      _parts = Int32List(n * 2);
      _rects = Int32List(n * 8);
      _joined = Uint8List(n * 2);
      _open = Int32List(n * 2);
      _heap = Int32List(n * 2);
    }
    final parents = _parents;
    final boxes = _rects;
    final joined = _joined;
    final open = _open;
    final heap = _heap;
    int find(int start) {
      var k = start;
      while (parents[k] != k) {
        k = parents[k] = parents[parents[k]];
      }
      return k;
    }

    var openCount = 0;
    var heapCount = 0;
    // Returns the first position in [open], from [from], of a part whose
    // edge [edge], 1 for its top or 3 for its bottom, is below [y]. As the
    // open parts don't overlap, their bottoms are in order too.
    int search(int edge, int y, int from) {
      var lo = from;
      var hi = openCount;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (boxes[4 * open[mid] + edge] > y) {
          hi = mid;
        } else {
          lo = mid + 1;
        }
      }
      return lo;
    }

    final finishing = _finishing..clear();
    final done = _done..clear();
    // Moves the parts in [finishing] to [done], in order of k, which is the
    // order they were opened in.
    void finish() {
      finishing.sort();
      for (final p in finishing) {
        done
          ..add(boxes[4 * p])
          ..add(boxes[4 * p + 1])
          ..add(boxes[4 * p + 2])
          ..add(boxes[4 * p + 3])
          ..add(p);
      }
      finishing.clear();
    }

    for (var k = 0; k < n; k++) {
      parents[k] = k;
      joined[k] = 0;
      final e = 4 * ids[k];
      var lx = rects[e];
      var ly = rects[e + 1];
      var ux = rects[e + 2];
      var uy = rects[e + 3];
      // Parts that end at or left of this entry's left edge are done: no
      // later entry starts further left, so none can overlap them.
      while (heapCount > 0 && boxes[4 * heap[0] + 2] <= lx) {
        final p = heap[0];
        final last = heap[--heapCount];
        final key = boxes[4 * last + 2];
        var i = 0;
        for (var c = 1; c < heapCount; c = 2 * i + 1) {
          if (c + 1 < heapCount &&
              boxes[4 * heap[c + 1] + 2] < boxes[4 * heap[c] + 2]) {
            c++;
          }
          if (boxes[4 * heap[c] + 2] >= key) {
            break;
          }
          heap[i] = heap[c];
          i = c;
        }
        heap[i] = last;
        if (joined[p] == 0) {
          // Its top is the only one at that height.
          final i = search(1, boxes[4 * p + 1] - 1, 0);
          open.setRange(i, openCount - 1, open, i + 1);
          openCount--;
          finishing.add(p);
        }
      }
      if (finishing.isNotEmpty) {
        finish();
      }
      // Joins the parts the entry overlaps. They all overlap its left edge's
      // column, so those whose ranges overlap the entry's overlap it. The
      // grown rectangle then overlaps no other part, as their ranges lie
      // past those of the parts joined.
      final lower = search(3, ly, 0);
      final upper = search(1, uy - 1, lower);
      for (var i = lower; i < upper; i++) {
        final p = open[i];
        final q = 4 * p;
        lx = math.min(lx, boxes[q]);
        ly = math.min(ly, boxes[q + 1]);
        ux = math.max(ux, boxes[q + 2]);
        uy = math.max(uy, boxes[q + 3]);
        parents[find(p)] = k;
        joined[p] = 1;
      }
      boxes
        ..[4 * k] = lx
        ..[4 * k + 1] = ly
        ..[4 * k + 2] = ux
        ..[4 * k + 3] = uy;
      // Puts the new part in the place of the parts it joined.
      final count = openCount - (upper - lower) + 1;
      open.setRange(lower + 1, count, open, upper);
      open[lower] = k;
      openCount = count;
      var i = heapCount++;
      while (i > 0) {
        final parent = (i - 1) >> 1;
        if (boxes[4 * heap[parent] + 2] <= ux) {
          break;
        }
        heap[i] = heap[parent];
        i = parent;
      }
      heap[i] = k;
    }
    for (var i = 0; i < openCount; i++) {
      finishing.add(open[i]);
    }
    finish();
    if (_oneBox(done, n, ids, addPart, setPart)) {
      return;
    }
    for (var m = 0; m < done.length; m += 5) {
      _parts[find(done[m + 4])] = addPart(
        done[m],
        done[m + 1],
        done[m + 2],
        done[m + 3],
      );
    }
    for (var k = 0; k < n; k++) {
      setPart(ids[k], _parts[find(k)]);
    }
  }

  /// Makes the [n] entries [ids] one part, the bounding box of [parts], if
  /// that box's area is less than the parts' total area.
  ///
  /// Returns whether it did.
  static bool _oneBox(
    List<int> parts,
    int n,
    List<int> ids,
    int Function(int lx, int ly, int ux, int uy) addPart,
    void Function(int id, int part) setPart,
  ) {
    if (parts.length <= 5) {
      return false;
    }
    var lx = parts[0];
    var ly = parts[1];
    var ux = parts[2];
    var uy = parts[3];
    var area = 0;
    for (var m = 0; m < parts.length; m += 5) {
      lx = math.min(lx, parts[m]);
      ly = math.min(ly, parts[m + 1]);
      ux = math.max(ux, parts[m + 2]);
      uy = math.max(uy, parts[m + 3]);
      area += (parts[m + 2] - parts[m]) * (parts[m + 3] - parts[m + 1]);
    }
    if ((ux - lx) * (uy - ly) >= area) {
      return false;
    }
    final part = addPart(lx, ly, ux, uy);
    for (var k = 0; k < n; k++) {
      setPart(ids[k], part);
    }
    return true;
  }
}
