import 'dart:math';

import '../local/local_store.dart';
import '../models/account.dart';
import '../../core/search/product_search.dart';
import '../models/catalog.dart';
import '../models/engagement.dart';
import '../models/order.dart';
import '../sources/demo_catalog.dart';

//==============================================================================
// SPOCART — Repositories (the backend seam)
//------------------------------------------------------------------------------
// Controllers only ever talk to these abstract repositories. Two
// implementations exist for each:
//
//   • Http*  (lib/data/repositories/http_repositories.dart) — the SPOCART API
//     on PostgreSQL + Razorpay. Used by default.
//   • Demo*  (this file) — fully on-device, no server. Used by the widget
//     tests and when the app runs with --dart-define=USE_DEMO_BACKEND=true.
//
// Every failure surfaces as [AppException] with a user-safe message.
//==============================================================================

class AppException implements Exception {
  const AppException(this.message);

  final String message;

  @override
  String toString() => message;
}

Future<void> _latency([int ms = 350]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// Identifies whose data the per-account demo repositories read and write.
class AccountKey {
  String? mobile;

  String scoped(String key) => '${mobile ?? 'guest'}:$key';
}

//------------------------------------------------------------------------------
// Catalogue
//------------------------------------------------------------------------------
abstract class CatalogRepository {
  Future<List<ProductCategory>> fetchCategories();
  Future<List<Product>> fetchProducts();

  /// Product ids in best-seller order: what actually sold in the last 30 days,
  /// with any products an admin pinned in front. May be empty when nothing has
  /// sold yet — callers fall back to the catalogue's own "popular" flag.
  Future<List<String>> fetchBestSellerIds({int limit});

  /// Products with a price the seller actually dropped, or stock the seller
  /// actually tracks and is running low. Empty is normal.
  Future<List<Deal>> fetchDeals({int limit});

  /// Newest products first, so a fresh range is visible before it has any
  /// sales history to rank on.
  Future<List<Product>> fetchNewLaunches({int limit});

  /// The one offer to show right now, or null. Never throws for "no offer".
  Future<Promotion?> fetchActivePromotion();

  /// The product carrying a scanned barcode. Throws an [AppException] when no
  /// product has that code — the app says so rather than guessing at one.
  Future<Product> productByBarcode(String code);

  /// Plain-language product help. The server answers from the assistant when
  /// the business has switched it on, and from the ordinary search otherwise —
  /// [AssistResult.fromAssistant] says which.
  Future<AssistResult> assist(String query);
}

/// What the server suggested, and where it came from. The products are always
/// real catalogue entries: the server drops anything the assistant invents.
class AssistResult {
  const AssistResult({
    required this.products,
    required this.answer,
    required this.fromAssistant,
  });

  final List<Product> products;

  /// A sentence or two from the assistant. Empty when the plain search answered.
  final String answer;
  final bool fromAssistant;

  static const AssistResult empty =
      AssistResult(products: <Product>[], answer: '', fromAssistant: false);

  factory AssistResult.fromJson(Map<String, dynamic> json) => AssistResult(
        products: (json['products'] as List<dynamic>? ?? const <dynamic>[])
            .map((dynamic e) => Product.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList(),
        answer: json['answer'] as String? ?? '',
        fromAssistant: json['source'] == 'ai',
      );
}

//------------------------------------------------------------------------------
// Analytics
//------------------------------------------------------------------------------

abstract class AnalyticsRepository {
  /// Reports a batch of counts. Throws on failure so the caller can keep them
  /// for the next attempt; a lost batch costs a count, never an order.
  Future<void> report({
    required String deviceId,
    required String platform,
    required List<Map<String, dynamic>> events,
  });
}

/// The demo backend has nowhere to report to, so it quietly does nothing.
class DemoAnalyticsRepository implements AnalyticsRepository {
  const DemoAnalyticsRepository();

  @override
  Future<void> report({
    required String deviceId,
    required String platform,
    required List<Map<String, dynamic>> events,
  }) async {}
}

//------------------------------------------------------------------------------
// Rewards
//------------------------------------------------------------------------------

abstract class RewardRepository {
  /// The whole Rewards screen in one call. When the programme is switched off
  /// the server says so and the app shows nothing.
  Future<RewardsSummary> fetchRewards();

  /// Every credit movement, newest first.
  Future<List<CreditEntry>> fetchLedger({int offset, int limit});

  /// Claims today's check-in. Claiming twice in a day earns nothing the second
  /// time — the server decides, using its own date.
  Future<CheckInResult> checkIn();
}

/// Rewards are a business programme run from the admin panel, so the offline
/// demo backend reports it as switched off rather than inventing a balance.
class DemoRewardRepository implements RewardRepository {
  const DemoRewardRepository();

  @override
  Future<RewardsSummary> fetchRewards() async {
    await _latency(200);
    return RewardsSummary.off;
  }

  @override
  Future<List<CreditEntry>> fetchLedger({int offset = 0, int limit = 25}) async =>
      const <CreditEntry>[];

  @override
  Future<CheckInResult> checkIn() async =>
      throw const AppException('Daily check-in is not switched on.');
}

//------------------------------------------------------------------------------
// Reviews
//------------------------------------------------------------------------------

abstract class ReviewRepository {
  /// Approved reviews for a product, newest first, with the star summary.
  Future<ReviewPage> fetchReviews(String productId, {int offset, int limit});

  /// Products this buyer has received and not yet reviewed.
  Future<List<ReviewableProduct>> fetchReviewable();

  /// Writes or replaces this buyer's review. The server refuses it unless they
  /// have a delivered order for that product.
  Future<ProductReview> submit(
    String productId, {
    required int rating,
    required String title,
    required String body,
    List<String> photos,
  });

  Future<void> remove(String reviewId);
}

/// Offline there are no other buyers and no delivered orders to prove, so the
/// demo backend keeps the buyer's own reviews on the device.
class DemoReviewRepository implements ReviewRepository {
  DemoReviewRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;

  String get _key => _account.scoped('reviews');

  Future<List<ProductReview>> _load() async {
    final List<Map<String, dynamic>>? raw = await _store.readList(_key);
    return raw == null
        ? <ProductReview>[]
        : raw.map(ProductReview.fromJson).toList();
  }

  Future<void> _write(List<ProductReview> list) => _store.writeJson(
        _key,
        list
            .map((ProductReview r) => <String, dynamic>{
                  'id': r.id,
                  'productId': r.productId,
                  'rating': r.rating,
                  'title': r.title,
                  'body': r.body,
                  'photos': r.photos,
                  'createdAt': r.createdAt.toIso8601String(),
                  'author': r.author,
                  'verifiedBuyer': r.verifiedBuyer,
                  'mine': true,
                })
            .toList(),
      );

  @override
  Future<ReviewPage> fetchReviews(String productId,
      {int offset = 0, int limit = 10}) async {
    await _latency(250);
    final List<ProductReview> mine = (await _load())
        .where((ProductReview r) => r.productId == productId)
        .toList();
    if (mine.isEmpty) return ReviewPage.empty;
    final Map<int, int> breakdown = <int, int>{1: 0, 2: 0, 3: 0, 4: 0, 5: 0};
    for (final ProductReview r in mine) {
      breakdown[r.rating] = (breakdown[r.rating] ?? 0) + 1;
    }
    final double average =
        mine.fold<int>(0, (int t, ProductReview r) => t + r.rating) / mine.length;
    return ReviewPage(
      reviews: mine,
      total: mine.length,
      average: double.parse(average.toStringAsFixed(1)),
      breakdown: breakdown,
    );
  }

  @override
  Future<List<ReviewableProduct>> fetchReviewable() async {
    await _latency(200);
    return const <ReviewableProduct>[];
  }

  @override
  Future<ProductReview> submit(
    String productId, {
    required int rating,
    required String title,
    required String body,
    List<String> photos = const <String>[],
  }) async {
    await _latency(350);
    final List<ProductReview> all = await _load();
    all.removeWhere((ProductReview r) => r.productId == productId);
    final ProductReview review = ProductReview(
      id: Ids.local(),
      productId: productId,
      rating: rating,
      title: title,
      body: body,
      photos: photos,
      createdAt: DateTime.now(),
      author: 'You',
      mine: true,
    );
    all.insert(0, review);
    await _write(all);
    return review;
  }

  @override
  Future<void> remove(String reviewId) async {
    final List<ProductReview> all = await _load();
    all.removeWhere((ProductReview r) => r.id == reviewId);
    await _write(all);
  }
}

class DemoCatalogRepository implements CatalogRepository {
  const DemoCatalogRepository();

  @override
  Future<List<ProductCategory>> fetchCategories() async {
    await _latency(250);
    return kDemoCategories;
  }

  @override
  Future<List<Product>> fetchProducts() async {
    await _latency(450);
    return kDemoProducts;
  }

  /// The demo backend has no order history to rank, so it stands in with the
  /// catalogue's own "popular" flag.
  @override
  Future<List<String>> fetchBestSellerIds({int limit = 10}) async {
    await _latency(200);
    return kDemoProducts
        .where((Product p) => p.popular)
        .take(limit)
        .map((Product p) => p.id)
        .toList(growable: false);
  }

  /// Offline there is no price history and no stock count, so there are no
  /// honest deals to show. The shelf simply stays hidden.
  @override
  Future<List<Deal>> fetchDeals({int limit = 20}) async {
    await _latency(200);
    return const <Deal>[];
  }

  @override
  Future<List<Product>> fetchNewLaunches({int limit = 10}) async {
    await _latency(200);
    return kDemoProducts.reversed.take(limit).toList(growable: false);
  }

  /// Offers come from the admin panel, which the demo backend does not have.
  @override
  Future<Promotion?> fetchActivePromotion() async {
    await _latency(150);
    return null;
  }

  /// The demo catalogue carries no barcodes, so every scan is honestly a miss.
  @override
  Future<Product> productByBarcode(String code) async {
    await _latency(300);
    throw const AppException('No SPOCART product carries that barcode.');
  }

  /// Offline there is no assistant, so the on-device search answers.
  @override
  Future<AssistResult> assist(String query) async {
    await _latency(250);
    return AssistResult(
      products: searchProducts(kDemoProducts, query)
          .take(8)
          .map((SearchHit h) => h.product)
          .toList(),
      answer: '',
      fromAssistant: false,
    );
  }
}

//------------------------------------------------------------------------------
// Authentication (mobile OTP)
//------------------------------------------------------------------------------
class OtpChallenge {
  const OtpChallenge({
    required this.mobile,
    required this.expiresAt,
    this.demoCode,
  });

  final String mobile;
  final DateTime expiresAt;

  /// The code itself, shown on screen when no SMS can be delivered: the demo
  /// backend always sets it, and a development API server sets it while it is
  /// on the console driver. A production server never sends it.
  final String? demoCode;
}

abstract class AuthRepository {
  Future<OtpChallenge> sendOtp(String mobile);
  Future<UserSession> verifyOtp(String mobile, String code);

  /// The cached session from the last sign-in, or null. Never hits the network.
  Future<UserSession?> restoreSession();

  /// Fresh copy of the session from the server (profile, credit limit).
  /// Returns null when the session is no longer valid.
  Future<UserSession?> refreshSession();

  Future<UserSession> saveProfile(BusinessProfile profile);

  /// Sends a code to [newMobile] so the account can be moved to it. The number
  /// is not changed yet — [confirmMobileChange] does that.
  Future<OtpChallenge> requestMobileChange(String newMobile);

  /// Verifies the code sent to [newMobile] and returns the updated session.
  /// Other devices are signed out by the server.
  Future<UserSession> confirmMobileChange(String newMobile, String code);

  Future<void> signOut();

  /// Closes the account for good: the server strips every personal detail and
  /// retires the mobile number, keeping only the orders and invoices it is
  /// legally required to. Signs this device out as a side effect. Irreversible,
  /// so the caller must confirm with the buyer first.
  Future<void> deleteAccount();
}

class DemoAuthRepository implements AuthRepository {
  DemoAuthRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;
  final Random _random = Random();
  final Map<String, String> _pendingCodes = <String, String>{};

  @override
  Future<OtpChallenge> sendOtp(String mobile) async {
    await _latency(600);
    final String code = (100000 + _random.nextInt(900000)).toString();
    _pendingCodes[mobile] = code;
    return OtpChallenge(
      mobile: mobile,
      expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      demoCode: code,
    );
  }

  @override
  Future<UserSession> verifyOtp(String mobile, String code) async {
    await _latency(700);
    final String? expected = _pendingCodes[mobile];
    if (expected == null) {
      throw const AppException('This OTP has expired. Please request a new one.');
    }
    if (expected != code) {
      throw const AppException('Incorrect OTP. Please check and try again.');
    }
    _pendingCodes.remove(mobile);

    final UserSession? previous = await restoreSession();
    final UserSession session = UserSession(
      mobile: mobile,
      signedInAt: DateTime.now(),
      profile: previous?.mobile == mobile ? previous?.profile : null,
      creditLimit: previous?.creditLimit ?? 100000,
    );
    await _save(session);
    return session;
  }

  @override
  Future<UserSession?> restoreSession() async {
    final Map<String, dynamic>? json = await _store.readMap(StoreKeys.session);
    if (json == null) return null;
    try {
      final UserSession session = UserSession.fromJson(json);
      _account.mobile = session.mobile;
      return session;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<UserSession?> refreshSession() => restoreSession();

  @override
  Future<UserSession> saveProfile(BusinessProfile profile) async {
    await _latency(400);
    final UserSession? current = await restoreSession();
    if (current == null) throw const AppException('You are not signed in.');
    final UserSession updated = current.copyWith(profile: profile);
    await _save(updated);
    return updated;
  }

  @override
  Future<OtpChallenge> requestMobileChange(String newMobile) async {
    final UserSession? current = await restoreSession();
    if (current == null) throw const AppException('You are not signed in.');
    if (current.mobile == newMobile) {
      throw const AppException('That is already your registered number.');
    }
    await _latency(600);
    final String code = (100000 + _random.nextInt(900000)).toString();
    _pendingCodes['change:$newMobile'] = code;
    return OtpChallenge(
      mobile: newMobile,
      expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      demoCode: code,
    );
  }

  @override
  Future<UserSession> confirmMobileChange(String newMobile, String code) async {
    await _latency(700);
    final String? expected = _pendingCodes['change:$newMobile'];
    if (expected == null) {
      throw const AppException('This OTP has expired. Please request a new one.');
    }
    if (expected != code) {
      throw const AppException('Incorrect OTP. Please check and try again.');
    }
    _pendingCodes.remove('change:$newMobile');

    final UserSession? current = await restoreSession();
    if (current == null) throw const AppException('You are not signed in.');
    // Demo data is stored per mobile number; the API keys everything by user
    // id, so only the demo backend has to carry it across.
    await _moveScopedData(current.mobile, newMobile);
    final UserSession updated = current.copyWith(
      mobile: newMobile,
      profile: current.profile?.copyWith(mobile: newMobile),
    );
    await _save(updated);
    return updated;
  }

  Future<void> _moveScopedData(String from, String to) async {
    if (from == to) return;
    for (final String key in StoreKeys.scoped) {
      final String oldKey = '$from:$key';
      final List<Map<String, dynamic>>? list = await _store.readList(oldKey);
      if (list != null) {
        await _store.writeJson('$to:$key', list);
      } else {
        final Map<String, dynamic>? map = await _store.readMap(oldKey);
        if (map != null) {
          await _store.writeJson('$to:$key', map);
        } else {
          final List<String>? strings = await _store.readStrings(oldKey);
          if (strings == null) continue;
          await _store.writeJson('$to:$key', strings);
        }
      }
      await _store.remove(oldKey);
    }
  }

  Future<void> _save(UserSession session) {
    _account.mobile = session.mobile;
    return _store.writeJson(StoreKeys.session, session.toJson());
  }

  @override
  Future<void> signOut() {
    _account.mobile = null;
    return _store.remove(StoreKeys.session);
  }

  @override
  Future<void> deleteAccount() async {
    // Demo data only ever lived on this device, so wiping every key this
    // account owns is the honest equivalent of the server erasing it.
    for (final String key in StoreKeys.scoped) {
      await _store.remove(_account.scoped(key));
    }
    await signOut();
  }
}

//------------------------------------------------------------------------------
// Orders, payments, invoices, dashboard
//------------------------------------------------------------------------------

/// What the app sends to place an order. [snapshot] is the fully priced order
/// the cart produced; the API re-prices from [lines] and ignores the totals.
class OrderRequest {
  const OrderRequest({
    required this.snapshot,
    required this.lines,
    required this.addressId,
    required this.paymentMethod,
  });

  final Order snapshot;
  final List<CartLine> lines;
  final String addressId;
  final PaymentMethod paymentMethod;
}

abstract class OrderRepository {
  Future<List<Order>> fetchOrders();
  Future<PlaceOrderResult> placeOrder(OrderRequest request);

  /// Confirms a Razorpay checkout; returns the paid order.
  Future<Order> verifyPayment(PaymentProof proof);

  /// A fresh checkout for an order still awaiting payment.
  Future<PlaceOrderResult> retryPayment(String orderId);

  Future<List<Invoice>> fetchInvoices();

  /// A Razorpay session to settle an unpaid Pay Later invoice. The order it
  /// belongs to is unchanged apart from its checkout session, so the caller
  /// already holds the [Order] to pay against.
  Future<CheckoutSession> payInvoice(String invoiceId);

  Future<DashboardStats> fetchDashboard({required double creditLimit});
}

class DemoOrderRepository implements OrderRepository {
  DemoOrderRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;

  String get _key => _account.scoped(StoreKeys.orders);

  /// Demo fulfilment: with no warehouse behind the app, an order moves through
  /// the pipeline on a compressed clock so tracking has something to show.
  static const List<Duration> _stageAfter = <Duration>[
    Duration.zero,
    Duration(minutes: 3),
    Duration(minutes: 15),
    Duration(hours: 2),
    Duration(hours: 8),
  ];

  @override
  Future<List<Order>> fetchOrders() async {
    await _latency(400);
    return _load();
  }

  Future<List<Order>> _load() async {
    final List<Map<String, dynamic>>? raw = await _store.readList(_key);
    if (raw == null) return const <Order>[];
    final List<Order> orders = <Order>[];
    for (final Map<String, dynamic> json in raw) {
      try {
        orders.add(_advance(Order.fromJson(json)));
      } catch (_) {
        // Skip a corrupt entry rather than losing the whole history.
      }
    }
    orders.sort((a, b) => b.placedAt.compareTo(a.placedAt));
    return orders;
  }

  Order _advance(Order order) {
    if (order.status == OrderStatus.cancelled ||
        order.status == OrderStatus.paymentPending) {
      return order;
    }
    final Duration elapsed = DateTime.now().difference(order.placedAt);
    int stage = 0;
    for (int i = 0; i < _stageAfter.length; i++) {
      if (elapsed >= _stageAfter[i]) stage = i;
    }
    final OrderStatus derived = kTrackingSteps[stage];
    if (derived.index <= order.status.index) return order;
    return order.copyWith(
      status: derived,
      statusUpdatedAt: order.placedAt.add(_stageAfter[stage]),
    );
  }

  @override
  Future<PlaceOrderResult> placeOrder(OrderRequest request) async {
    await _latency(900);
    // No gateway in demo mode: online orders are treated as paid on the spot.
    final bool credit = request.paymentMethod == PaymentMethod.payLater;
    final Order order =
        request.snapshot.copyWith(status: OrderStatus.placed, paid: !credit);
    final List<Map<String, dynamic>> raw =
        await _store.readList(_key) ?? <Map<String, dynamic>>[];
    raw.insert(0, order.toJson());
    await _store.writeJson(_key, raw);
    return PlaceOrderResult(order: order);
  }

  @override
  Future<Order> verifyPayment(PaymentProof proof) async {
    throw const AppException('Online payment needs the SPOCART server.');
  }

  @override
  Future<PlaceOrderResult> retryPayment(String orderId) async {
    throw const AppException('Online payment needs the SPOCART server.');
  }

  @override
  Future<CheckoutSession> payInvoice(String invoiceId) async {
    throw const AppException('Online payment needs the SPOCART server.');
  }

  @override
  Future<List<Invoice>> fetchInvoices() async {
    final List<Order> orders = await _load();
    return orders
        .where((o) => o.status != OrderStatus.cancelled)
        .map((o) => Invoice(
              id: o.invoiceId,
              orderId: o.id,
              date: o.placedAt,
              amount: o.total,
              paid: o.paid,
            ))
        .toList(growable: false);
  }

  @override
  Future<DashboardStats> fetchDashboard({required double creditLimit}) async {
    final List<Order> orders = await _load();
    final List<Order> live =
        orders.where((o) => o.status != OrderStatus.cancelled).toList();
    final double outstanding = live
        .where((o) => !o.paid)
        .fold(0, (sum, o) => sum + o.total);
    final Set<String> seen = <String>{};
    int repeats = 0;
    for (final Order o in live.reversed) {
      if (o.lines.any((l) => seen.contains(l.productId))) repeats++;
      seen.addAll(o.lines.map((l) => l.productId));
    }
    final List<Map<String, dynamic>>? quotes =
        await _store.readList(_account.scoped(StoreKeys.quotes));
    return DashboardStats(
      totalPurchases: live.fold(0, (sum, o) => sum + o.total),
      pendingOrders: live.where((o) => o.status.isOpen).length,
      outstandingPayment: outstanding,
      savedQuotations: quotes?.length ?? 0,
      repeatOrders: repeats,
      availableCredit: (creditLimit - outstanding).clamp(0, creditLimit),
      creditLimit: creditLimit,
    );
  }
}

//------------------------------------------------------------------------------
// Addresses
//------------------------------------------------------------------------------
/// City and state behind an Indian PIN code, as the server resolved it.
class PincodeLocation {
  const PincodeLocation({
    required this.pincode,
    required this.city,
    required this.district,
    required this.state,
  });

  final String pincode;
  final String city;
  final String district;
  final String state;

  factory PincodeLocation.fromJson(Map<String, dynamic> json) => PincodeLocation(
        pincode: json['pincode'] as String,
        city: json['city'] as String? ?? '',
        district: json['district'] as String? ?? '',
        state: json['state'] as String? ?? '',
      );
}

abstract class AddressRepository {
  Future<List<Address>> fetchAddresses();

  /// Creates (new id) or updates (existing id). Returns the saved row.
  Future<Address> save(Address address);
  Future<void> remove(String id);
  Future<void> setDefault(String id);

  /// Resolves [pincode] to a city and state. Throws an [AppException] when the
  /// PIN is unknown or the lookup is unavailable — the form then lets the buyer
  /// type both fields, so this never blocks saving an address.
  Future<PincodeLocation> lookupPincode(String pincode);
}

class DemoAddressRepository implements AddressRepository {
  DemoAddressRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;

  String get _key => _account.scoped(StoreKeys.addresses);

  Future<List<Address>> _load() async {
    final List<Map<String, dynamic>>? raw = await _store.readList(_key);
    return raw == null ? <Address>[] : raw.map(Address.fromJson).toList();
  }

  Future<void> _write(List<Address> list) =>
      _store.writeJson(_key, list.map((a) => a.toJson()).toList());

  @override
  Future<List<Address>> fetchAddresses() async {
    await _latency(250);
    return _load();
  }

  @override
  Future<Address> save(Address address) async {
    await _latency(300);
    final List<Address> list = await _load();
    final int i = list.indexWhere((a) => a.id == address.id);
    Address next = address;
    if (list.isEmpty) next = next.copyWith(isDefault: true);
    if (next.isDefault) {
      for (int j = 0; j < list.length; j++) {
        list[j] = list[j].copyWith(isDefault: false);
      }
    }
    if (i >= 0) {
      list[i] = next;
    } else {
      list.add(next);
    }
    await _write(list);
    return next;
  }

  @override
  Future<void> remove(String id) async {
    final List<Address> list = await _load();
    final bool wasDefault = list.any((a) => a.id == id && a.isDefault);
    list.removeWhere((a) => a.id == id);
    if (wasDefault && list.isNotEmpty) list[0] = list[0].copyWith(isDefault: true);
    await _write(list);
  }

  @override
  Future<void> setDefault(String id) async {
    final List<Address> list = await _load();
    await _write(list.map((a) => a.copyWith(isDefault: a.id == id)).toList());
  }

  /// The demo backend has no PIN service; it answers for a few PINs so the
  /// autofill can be exercised offline and reports the rest as unavailable.
  @override
  Future<PincodeLocation> lookupPincode(String pincode) async {
    await _latency(350);
    final PincodeLocation? known = kDemoPincodes[pincode];
    if (known == null) {
      throw const AppException(
          'PIN code lookup is unavailable right now. Please type your city and state.');
    }
    return known;
  }
}

/// A handful of real PINs for the offline demo backend.
const Map<String, PincodeLocation> kDemoPincodes = <String, PincodeLocation>{
  '411001': PincodeLocation(
      pincode: '411001', city: 'Pune City', district: 'Pune', state: 'Maharashtra'),
  '110001': PincodeLocation(
      pincode: '110001', city: 'New Delhi', district: 'Central Delhi', state: 'Delhi'),
  '560001': PincodeLocation(
      pincode: '560001', city: 'Bangalore North', district: 'Bangalore', state: 'Karnataka'),
  '700001': PincodeLocation(
      pincode: '700001', city: 'Kolkata', district: 'Kolkata', state: 'West Bengal'),
  '400001': PincodeLocation(
      pincode: '400001', city: 'Mumbai', district: 'Mumbai', state: 'Maharashtra'),
};

//------------------------------------------------------------------------------
// Team members
//------------------------------------------------------------------------------
abstract class TeamRepository {
  Future<List<TeamMember>> fetchMembers();
  Future<TeamMember> add(TeamMember member);
  Future<void> remove(String id);
}

class DemoTeamRepository implements TeamRepository {
  DemoTeamRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;

  String get _key => _account.scoped(StoreKeys.team);

  Future<List<TeamMember>> _load() async {
    final List<Map<String, dynamic>>? raw = await _store.readList(_key);
    return raw == null ? <TeamMember>[] : raw.map(TeamMember.fromJson).toList();
  }

  Future<void> _write(List<TeamMember> list) =>
      _store.writeJson(_key, list.map((m) => m.toJson()).toList());

  @override
  Future<List<TeamMember>> fetchMembers() async {
    await _latency(250);
    return _load();
  }

  @override
  Future<TeamMember> add(TeamMember member) async {
    final List<TeamMember> list = await _load()
      ..add(member);
    await _write(list);
    return member;
  }

  @override
  Future<void> remove(String id) async {
    final List<TeamMember> list = await _load()
      ..removeWhere((m) => m.id == id);
    await _write(list);
  }
}

//------------------------------------------------------------------------------
// Notifications
//------------------------------------------------------------------------------
class NotificationPage {
  const NotificationPage({required this.items, required this.unreadCount});

  final List<AppNotification> items;
  final int unreadCount;
}

abstract class NotificationRepository {
  Future<NotificationPage> fetchAll();
  Future<void> markRead(String id);
  Future<void> markAllRead();
  Future<void> clearAll();

  /// Demo only: the server writes notifications; the demo app writes its own.
  Future<void> push(AppNotification notification) async {}
}

class DemoNotificationRepository implements NotificationRepository {
  DemoNotificationRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;

  String get _key => _account.scoped(StoreKeys.notifications);

  Future<List<AppNotification>> _load() async {
    final List<Map<String, dynamic>>? raw = await _store.readList(_key);
    final List<AppNotification> list =
        raw == null ? <AppNotification>[] : raw.map(AppNotification.fromJson).toList();
    list.sort((a, b) => b.time.compareTo(a.time));
    return list;
  }

  Future<void> _write(List<AppNotification> list) =>
      _store.writeJson(_key, list.map((n) => n.toJson()).toList());

  @override
  Future<NotificationPage> fetchAll() async {
    await _latency(250);
    final List<AppNotification> list = await _load();
    return NotificationPage(
      items: list,
      unreadCount: list.where((n) => !n.read).length,
    );
  }

  @override
  Future<void> push(AppNotification notification) async {
    final List<AppNotification> list = await _load()
      ..insert(0, notification);
    await _write(list);
  }

  @override
  Future<void> markRead(String id) async {
    final List<AppNotification> list = await _load();
    await _write(list.map((n) => n.id == id ? n.copyWith(read: true) : n).toList());
  }

  @override
  Future<void> markAllRead() async {
    final List<AppNotification> list = await _load();
    await _write(list.map((n) => n.copyWith(read: true)).toList());
  }

  @override
  Future<void> clearAll() => _write(<AppNotification>[]);
}

//------------------------------------------------------------------------------
// Quotations
//------------------------------------------------------------------------------
class QuoteDraft {
  const QuoteDraft({
    required this.kind,
    required this.items,
    required this.notes,
    this.designFilePath,
    this.designFileName,
  });

  final QuoteKind kind;
  final List<QuoteItem> items;
  final String notes;

  /// Local path of the artwork picked by the buyer (uploaded by the repo).
  final String? designFilePath;
  final String? designFileName;
}

abstract class QuoteRepository {
  Future<List<QuoteRequest>> fetchAll();
  Future<QuoteRequest> submit(QuoteDraft draft);

  /// Buyer accepts a priced quotation. The server turns it into a
  /// paymentPending order at the quoted total and returns the Razorpay session
  /// to pay for it — the same shape as placing an order. Only valid while the
  /// quote is still `quoted`.
  Future<PlaceOrderResult> accept(String quoteId, {required String addressId});
}

class DemoQuoteRepository implements QuoteRepository {
  DemoQuoteRepository(this._store, this._account);

  final LocalStore _store;
  final AccountKey _account;

  String get _key => _account.scoped(StoreKeys.quotes);

  @override
  Future<List<QuoteRequest>> fetchAll() async {
    await _latency(300);
    final List<Map<String, dynamic>>? raw = await _store.readList(_key);
    if (raw == null) return const <QuoteRequest>[];
    final List<QuoteRequest> quotes = raw.map(QuoteRequest.fromJson).toList();
    quotes.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return quotes;
  }

  @override
  Future<QuoteRequest> submit(QuoteDraft draft) async {
    await _latency(800);
    final DateTime now = DateTime.now();
    final QuoteRequest quote = QuoteRequest(
      id: Ids.quote(now),
      kind: draft.kind,
      createdAt: now,
      items: draft.items,
      notes: draft.notes,
      designFileName: draft.designFileName,
    );
    final List<Map<String, dynamic>> raw =
        await _store.readList(_key) ?? <Map<String, dynamic>>[];
    raw.insert(0, quote.toJson());
    await _store.writeJson(_key, raw);
    return quote;
  }

  @override
  Future<PlaceOrderResult> accept(String quoteId,
      {required String addressId}) async {
    // Accepting creates a real Razorpay order, so there is nothing honest to
    // fake here — the same stance as verifyPayment / retryPayment.
    throw const AppException('Accepting a quotation needs the SPOCART server.');
  }
}

//------------------------------------------------------------------------------
// Cart & wishlist persistence (device-local in both modes)
//------------------------------------------------------------------------------
class CartStorage {
  CartStorage(this._store);

  final LocalStore _store;

  Future<List<CartLine>> load() async {
    final List<Map<String, dynamic>>? raw = await _store.readList(StoreKeys.cart);
    if (raw == null) return const <CartLine>[];
    return raw.map(CartLine.fromJson).toList();
  }

  Future<void> save(List<CartLine> lines) =>
      _store.writeJson(StoreKeys.cart, lines.map((l) => l.toJson()).toList());

  Future<List<String>> loadWishlist() async =>
      await _store.readStrings(StoreKeys.wishlist) ?? const <String>[];

  Future<void> saveWishlist(List<String> ids) =>
      _store.writeStrings(StoreKeys.wishlist, ids);

  /// True while the last cart change has not reached the server.
  Future<bool> isDirty() async =>
      (await _store.readStrings(StoreKeys.cartDirty))?.isNotEmpty ?? false;

  Future<void> setDirty(bool dirty) => dirty
      ? _store.writeStrings(StoreKeys.cartDirty, const <String>['1'])
      : _store.remove(StoreKeys.cartDirty);
}

/// The account's cart on the server, shared with the website (GET/PUT /cart).
abstract class CartSync {
  Future<List<CartLine>> fetch();
  Future<void> save(List<CartLine> lines);
}

//------------------------------------------------------------------------------
// Id generation (demo mode; the API assigns real ids)
//------------------------------------------------------------------------------
abstract final class Ids {
  static final Random _random = Random();

  static String _seq() => (1000 + _random.nextInt(9000)).toString();

  static String order(DateTime now) => 'SC-${now.year}-${_seq()}';
  static String invoice(DateTime now) => 'INV-${now.year}-${_seq()}';
  static String quote(DateTime now) => 'QT-${now.year}-${_seq()}';

  static String local() =>
      '${DateTime.now().microsecondsSinceEpoch}-${_random.nextInt(1 << 20)}';
}
