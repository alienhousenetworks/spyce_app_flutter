import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import '../../data/repositories/api_repositories.dart';
import '../network/api_client.dart';
import '../network/api_exception.dart';

final iapServiceProvider = Provider<IAPService>((ref) {
  final apiClient = ref.watch(apiClientProvider);
  final service = IAPService(apiClient);
  ref.onDispose(service.dispose);
  return service;
});

enum _VerifyOutcome { credited, usedByOtherAccount, failed }

/// Outcome of backend verification for a store purchase.
class IAPVerificationResult {
  const IAPVerificationResult({
    required this.productId,
    required this.success,
    required this.status,
    this.usedByOtherAccount = false,
  });

  final String productId;
  final bool success;

  /// The purchase was already credited to a different Spyce account.
  final bool usedByOtherAccount;
  final PurchaseStatus status;
}

enum IAPProductType {
  subscription,
  callPass,
}

class IAPProductItem {
  final String id;
  final String title;
  final String description;
  final String priceString;
  final double rawPrice;
  final String currencyCode;
  final IAPProductType type;
  final ProductDetails rawDetails;

  IAPProductItem({
    required this.id,
    required this.title,
    required this.description,
    required this.priceString,
    required this.rawPrice,
    required this.currencyCode,
    required this.type,
    required this.rawDetails,
  });
}

class IAPService {
  IAPService(this._apiClient) {
    _initIAPListener();
  }

  final ApiClient _apiClient;
  final InAppPurchase _iap = InAppPurchase.instance;
  StreamSubscription<List<PurchaseDetails>>? _subscription;

  final _purchaseStatusController = StreamController<PurchaseDetails>.broadcast();
  Stream<PurchaseDetails> get purchaseStatusStream => _purchaseStatusController.stream;

  /// Emits after the backend has (or has not) credited a purchase — UIs should
  /// listen here (not purchaseStatusStream) before showing premium as active.
  final _verificationController =
      StreamController<IAPVerificationResult>.broadcast();
  Stream<IAPVerificationResult> get verificationStream =>
      _verificationController.stream;

  List<ProductDetails> _availableProducts = [];
  List<ProductDetails> get availableProducts => _availableProducts;

  void _initIAPListener() {
    final purchaseUpdated = _iap.purchaseStream;
    _subscription = purchaseUpdated.listen(
      (List<PurchaseDetails> purchaseDetailsList) {
        _handlePurchaseUpdates(purchaseDetailsList);
      },
      onDone: () => _subscription?.cancel(),
      onError: (dynamic error) {
        debugPrint('[IAP] Stream error: $error');
      },
    );
  }

  /// Initialize and query product offerings from Apple App Store or Google Play
  Future<List<ProductDetails>> loadProducts(Set<String> productIds) async {
    final bool available = await _iap.isAvailable();
    if (!available) {
      debugPrint('[IAP] Store is not available on this device');
      return [];
    }

    final ProductDetailsResponse response = await _iap.queryProductDetails(productIds);
    if (response.error != null) {
      debugPrint('[IAP] Error querying products: ${response.error}');
    }

    _availableProducts = response.productDetails;
    return _availableProducts;
  }

  /// Buy a consumable pass (e.g. 1-Hour Pass, 6-Hour Pass)
  Future<bool> buyPass(ProductDetails product) async {
    final PurchaseParam purchaseParam = PurchaseParam(productDetails: product);
    // autoConsume would use the pass up before our server has credited it: when
    // that request fails, the money is gone and nothing can be retried.
    return await _iap.buyConsumable(
      purchaseParam: purchaseParam,
      autoConsume: !Platform.isAndroid,
    );
  }

  /// Buy an auto-renewable subscription (e.g. Monthly Premium)
  Future<bool> buySubscription(ProductDetails product) async {
    final PurchaseParam purchaseParam = PurchaseParam(productDetails: product);
    return await _iap.buyNonConsumable(purchaseParam: purchaseParam);
  }

  static bool _isPass(String productId) =>
      productId.contains('pass') || productId.contains('pkg');

  static bool _isPrivacyPass(String productId) =>
      productId.startsWith('privacy_pass_');

  /// Tell the store the purchase was delivered.
  Future<void> _finish(PurchaseDetails purchase) async {
    try {
      if (Platform.isAndroid && _isPass(purchase.productID)) {
        // Consuming also acknowledges it, and lets the pass be bought again.
        await _iap
            .getPlatformAddition<InAppPurchaseAndroidPlatformAddition>()
            .consumePurchase(purchase);
      } else if (purchase.pendingCompletePurchase) {
        await _iap.completePurchase(purchase);
      }
    } catch (e) {
      // Stays open in the store and is picked up by [retryUnfinished].
      debugPrint('[IAP] finish failed: $e');
    }
  }

  /// Credit purchases that were paid but never confirmed (app closed, no
  /// network). iOS delivers those by itself; Google Play must be asked.
  Future<void> retryUnfinished() async {
    if (!Platform.isAndroid) return;
    try {
      if (!await _iap.isAvailable()) return;
      final past = await _iap
          .getPlatformAddition<InAppPurchaseAndroidPlatformAddition>()
          .queryPastPurchases();
      final open = past.pastPurchases
          .where((p) =>
              p.status != PurchaseStatus.pending &&
              (p.pendingCompletePurchase || _isPass(p.productID)))
          .toList();
      if (open.isNotEmpty) await _handlePurchaseUpdates(open);
    } catch (e) {
      debugPrint('[IAP] retryUnfinished failed: $e');
    }
  }

  /// Process incoming purchase updates from StoreKit / Play Billing
  Future<void> _handlePurchaseUpdates(List<PurchaseDetails> purchaseDetailsList) async {
    for (final purchase in purchaseDetailsList) {
      if (!_purchaseStatusController.isClosed) {
        _purchaseStatusController.add(purchase);
      }

      if (purchase.status == PurchaseStatus.purchased ||
          purchase.status == PurchaseStatus.restored) {
        // Complete only when the backend credited it (or already had). On any
        // other failure leave it pending: the store re-delivers it on next
        // launch so it can be retried, and Google refunds it automatically if
        // it is never acknowledged, so a wrongly rejected purchase is never
        // charged without being credited.
        final outcome = await _verifyWithBackend(purchase);
        if (outcome != _VerifyOutcome.failed) await _finish(purchase);
        if (!_verificationController.isClosed) {
          _verificationController.add(IAPVerificationResult(
            productId: purchase.productID,
            success: outcome == _VerifyOutcome.credited,
            usedByOtherAccount: outcome == _VerifyOutcome.usedByOtherAccount,
            status: purchase.status,
          ));
        }
      } else if (purchase.status == PurchaseStatus.pending) {
        // Slow payment (cash, bank approval): tell the screen to stop waiting.
        if (!_verificationController.isClosed) {
          _verificationController.add(IAPVerificationResult(
            productId: purchase.productID,
            success: false,
            status: purchase.status,
          ));
        }
      } else if (purchase.status == PurchaseStatus.error ||
          purchase.status == PurchaseStatus.canceled) {
        debugPrint('[IAP] Purchase ${purchase.status}: ${purchase.error}');
        if (!_verificationController.isClosed) {
          _verificationController.add(IAPVerificationResult(
            productId: purchase.productID,
            success: false,
            status: purchase.status,
          ));
        }
        if (purchase.pendingCompletePurchase) {
          await _iap.completePurchase(purchase);
        }
      }
    }
  }

  /// Server-side validation with Django backend
  Future<_VerifyOutcome> _verifyWithBackend(PurchaseDetails purchase) async {
    try {
      final platform = Platform.isIOS ? 'apple' : 'google';
      final receiptData = purchase.verificationData.serverVerificationData;

      final payload = {
        'store': platform,
        'receipt': receiptData,
        'product_id': purchase.productID,
        if (Platform.isAndroid) 'package_name': 'com.spycenow.spyce',
      };

      // Determine endpoint based on product prefix or default
      final String endpoint;
      if (_isPrivacyPass(purchase.productID)) {
        endpoint = '/privacy-pass/verify-purchase/';
      } else if (_isPass(purchase.productID)) {
        endpoint = '/call-time/verify-package-purchase/';
      } else {
        endpoint = '/subscription/verify-purchase/';
      }

      // Apple receipts list every purchase on the account; tell the server
      // which transaction this is so it verifies exactly this one.
      final txId = purchase.purchaseID;
      if (Platform.isIOS && txId != null && txId.isNotEmpty) {
        payload['transaction_id'] = txId;
      }

      final response = await _apiClient.post<dynamic>(endpoint, data: payload);
      // Also when this purchase was confirmed twice: the server answers
      // `already_processed` with the balance, without adding minutes again.
      return response != null ? _VerifyOutcome.credited : _VerifyOutcome.failed;
    } on ApiException catch (e) {
      // 409 = already used by a different Spyce account. Finish it, otherwise
      // the store keeps sending it (and refunds minutes that were received),
      // but do not tell this account that it got something.
      if (e.statusCode == 409) return _VerifyOutcome.usedByOtherAccount;
      debugPrint('[IAP] Backend verification failed (${e.statusCode}): ${e.message}');
      return _VerifyOutcome.failed;
    } catch (e) {
      debugPrint('[IAP] Backend verification failed: $e');
      return _VerifyOutcome.failed;
    }
  }

  /// Restore previous purchases
  Future<void> restorePurchases() async {
    await _iap.restorePurchases();
  }

  void dispose() {
    _subscription?.cancel();
    _subscription = null;
    _purchaseStatusController.close();
    _verificationController.close();
  }
}
