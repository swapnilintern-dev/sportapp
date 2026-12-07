import 'package:flutter/foundation.dart';

import '../data/models/catalog.dart';
import '../data/models/order.dart';
import '../data/repositories/repositories.dart';
import 'catalog_controller.dart';

//==============================================================================
// SPOCART — Cart & wishlist controllers
//------------------------------------------------------------------------------
// The cart stores (product, size, quantity) lines. Prices are always resolved
// through the catalogue so a slab change updates every total automatically.
//==============================================================================

class CartController extends ChangeNotifier {
  /// [remote] and [isSignedIn] are given with the real API only. Signed in,
  /// every change is also saved on the server, so the website shows the same
  /// cart. Without them (demo mode) the cart stays on this device.
  CartController(this._storage, this._catalog,
      {CartSync? remote, bool Function()? isSignedIn})
      : _remote = remote,
        _isSignedIn = isSignedIn ?? (() => false);

  static const double gstRate = 0.18;

  final CartStorage _storage;
  final CatalogController _catalog;
  final CartSync? _remote;
  final bool Function() _isSignedIn;

  /// Saves run one after another, so an older one never overwrites a newer one.
  Future<void> _push = Future<void>.value();

  List<CartLine> _lines = <CartLine>[];
  bool _loaded = false;

  List<CartLine> get lines => List<CartLine>.unmodifiable(_lines);
  bool get isEmpty => _lines.isEmpty;
  bool get loaded => _loaded;
  int get lineCount => _lines.length;
  int get totalUnits => _lines.fold(0, (sum, l) => sum + l.quantity);

  Future<void> load() async {
    if (_loaded) return;
    try {
      _lines = List<CartLine>.of(await _storage.load());
    } catch (_) {
      _lines = <CartLine>[];
    }
    _loaded = true;
    notifyListeners();
  }

  int quantityOf(String productId, {String? size}) {
    int total = 0;
    for (final CartLine l in _lines) {
      if (l.productId == productId && (size == null || l.size == size)) {
        total += l.quantity;
      }
    }
    return total;
  }

  CartLine? lineFor(String productId, {String? size}) {
    for (final CartLine l in _lines) {
      if (l.productId == productId && l.size == size) return l;
    }
    return null;
  }

  /// Adds [product]; a fresh line starts at the MOQ, an existing one grows by
  /// [qty]. Returns the resulting quantity on that line.
  int add(Product product, {int? qty, String? size}) {
    final CartLine? existing = lineFor(product.id, size: size);
    if (existing == null) {
      final int start = (qty ?? product.moq).clamp(1, 99999);
      _lines.add(CartLine(productId: product.id, quantity: start, size: size));
      _persist();
      return start;
    }
    final int next = existing.quantity + (qty ?? 1);
    _replace(existing, existing.copyWith(quantity: next));
    _persist();
    return next;
  }

  void setQuantity(CartLine line, int qty) {
    if (qty <= 0) {
      _lines.removeWhere((l) => l.key == line.key);
    } else {
      final CartLine? existing = lineFor(line.productId, size: line.size);
      if (existing == null) return;
      _replace(existing, existing.copyWith(quantity: qty));
    }
    _persist();
  }

  /// Removes [line] and returns the position it held, so the caller can offer
  /// an Undo that puts it back exactly where it was. Returns -1 if not found.
  int remove(CartLine line) {
    final int at = _lines.indexWhere((l) => l.key == line.key);
    if (at < 0) return -1;
    _lines.removeAt(at);
    _persist();
    return at;
  }

  /// Undo for [remove]: puts [line] back at [at]. If a line with the same
  /// product + size reappeared meanwhile, the quantities are merged instead.
  void restore(CartLine line, int at) {
    final CartLine? existing = lineFor(line.productId, size: line.size);
    if (existing != null) {
      _replace(existing,
          existing.copyWith(quantity: existing.quantity + line.quantity));
    } else {
      _lines.insert(at.clamp(0, _lines.length), line);
    }
    _persist();
  }

  /// Sets the size on an existing line (the cart's "Select size" fix). Merges
  /// into the line that already holds that size, if there is one.
  void setSize(CartLine line, String size) {
    if (line.size == size) return;
    final int at = _lines.indexWhere((l) => l.key == line.key);
    if (at < 0) return;
    final CartLine? sameSize = lineFor(line.productId, size: size);
    if (sameSize != null) {
      _lines.removeAt(at);
      _replace(sameSize,
          sameSize.copyWith(quantity: sameSize.quantity + line.quantity));
    } else {
      _lines[at] = line.copyWith(size: size);
    }
    _persist();
  }

  void clear() {
    _lines.clear();
    _persist();
  }

  void _replace(CartLine oldLine, CartLine newLine) {
    final int i = _lines.indexWhere((l) => l.key == oldLine.key);
    if (i >= 0) _lines[i] = newLine;
  }

  void _persist() {
    notifyListeners();
    _storage.save(_lines);
    if (_remote != null && _isSignedIn()) _pushToServer();
  }

  //----------------------------------------------------------------------------
  // Server sync (same cart on the app and the website)
  //----------------------------------------------------------------------------
  bool get _canSync => _remote != null && _isSignedIn();

  /// Sends the whole cart. A failure (offline) leaves the dirty flag set, so
  /// the next app start sends it again instead of loading an older copy.
  Future<void> _pushToServer() {
    final List<CartLine> snapshot = List<CartLine>.of(_lines);
    _push = _push.then((_) async {
      try {
        await _storage.setDirty(true);
        await _remote!.save(snapshot);
        await _storage.setDirty(false);
      } catch (e) {
        debugPrint('Cart not synced yet: $e');
      }
    });
    return _push;
  }

  /// App start, already signed in: load the account's cart from the server,
  /// which has the latest copy (it may have changed on the website). If this
  /// device has a change the server never got, send that instead.
  Future<void> pullFromServer() async {
    if (!_canSync) return;
    try {
      if (await _storage.isDirty()) {
        await _pushToServer();
        return;
      }
      _lines = List<CartLine>.of(await _remote!.fetch());
      _storage.save(_lines);
      notifyListeners();
    } catch (e) {
      debugPrint('Could not load the saved cart: $e');
    }
  }

  /// Right after sign-in: keep what was added before signing in AND what the
  /// account already had (e.g. from the website). Same line twice → the
  /// larger quantity. The result is saved back to the server.
  Future<void> mergeWithServer() async {
    if (!_canSync) return;
    try {
      for (final CartLine s in await _remote!.fetch()) {
        final CartLine? mine = lineFor(s.productId, size: s.size);
        if (mine == null) {
          _lines.add(s);
        } else if (s.quantity > mine.quantity) {
          _replace(mine, mine.copyWith(quantity: s.quantity));
        }
      }
      _persist();
    } catch (e) {
      debugPrint('Could not load the saved cart: $e');
    }
  }

  //----------------------------------------------------------------------------
  // Money
  //----------------------------------------------------------------------------
  Product? productOf(CartLine line) => _catalog.productById(line.productId);

  double unitPrice(CartLine line) =>
      productOf(line)?.priceForQuantity(line.quantity) ?? 0;

  double lineTotal(CartLine line) => unitPrice(line) * line.quantity;

  double get subtotal => _lines.fold(0, (sum, l) => sum + lineTotal(l));
  double get gst => subtotal * gstRate;
  double get total => subtotal + gst;

  /// Lines whose quantity is below the product's MOQ (blocks checkout).
  List<CartLine> get belowMoq => _lines
      .where((l) => (productOf(l)?.moq ?? 1) > l.quantity)
      .toList(growable: false);

  /// Lines whose product no longer exists in the catalogue.
  List<CartLine> get orphaned =>
      _lines.where((l) => productOf(l) == null).toList(growable: false);

  /// True when [product] is sold in sizes, so a cart line must carry one.
  bool requiresSize(Product product) => product.sizes.isNotEmpty;

  /// Lines on a sized product that carry no size. The server rejects these at
  /// checkout, so the cart blocks them first and offers a size picker.
  List<CartLine> get missingSize => _lines.where((l) {
        final Product? p = productOf(l);
        return p != null &&
            requiresSize(p) &&
            (l.size == null || l.size!.isEmpty);
      }).toList(growable: false);

  /// Frozen copies of every line for an order snapshot.
  List<OrderLine> toOrderLines() {
    final List<OrderLine> out = <OrderLine>[];
    for (final CartLine l in _lines) {
      final Product? p = productOf(l);
      if (p == null) continue;
      out.add(OrderLine(
        productId: p.id,
        name: p.name,
        image: p.primaryImage,
        unit: p.unit,
        quantity: l.quantity,
        unitPrice: p.priceForQuantity(l.quantity),
        size: l.size,
      ));
    }
    return out;
  }
}

class WishlistController extends ChangeNotifier {
  WishlistController(this._storage);

  final CartStorage _storage;

  List<String> _ids = <String>[];
  bool _loaded = false;

  List<String> get ids => List<String>.unmodifiable(_ids);
  bool get isEmpty => _ids.isEmpty;
  int get count => _ids.length;
  bool get loaded => _loaded;

  Future<void> load() async {
    if (_loaded) return;
    try {
      _ids = List<String>.of(await _storage.loadWishlist());
    } catch (_) {
      _ids = <String>[];
    }
    _loaded = true;
    notifyListeners();
  }

  bool contains(String productId) => _ids.contains(productId);

  /// Returns true when the product is now saved, false when removed.
  bool toggle(String productId) {
    final bool saved;
    if (_ids.contains(productId)) {
      _ids.remove(productId);
      saved = false;
    } else {
      _ids.insert(0, productId);
      saved = true;
    }
    _persist();
    return saved;
  }

  void remove(String productId) {
    _ids.remove(productId);
    _persist();
  }

  void clear() {
    _ids.clear();
    _persist();
  }

  void _persist() {
    notifyListeners();
    _storage.saveWishlist(_ids);
  }
}
