import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:intl/intl.dart';

import '../../core/legal/legal_urls.dart';
import '../../core/services/iap_service.dart';
import '../../core/theme/spyce_colors.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../../shared/widgets/spyce_widgets.dart';
import 'subscription_provider.dart';

class SubscriptionPaywall extends ConsumerStatefulWidget {
  const SubscriptionPaywall({
    super.key,
    this.status,
    this.onPurchased,
    this.allowClose = true,
    this.title = 'Unlock SPYCE Premium',
    this.subtitle =
        'Keep discovering, matching, and chatting without interruption.',
  });

  final SubscriptionStatus? status;

  /// Called after a store purchase has been verified by the backend and the
  /// shared subscription state refreshed (e.g. to close / hide the paywall).
  final FutureOr<void> Function()? onPurchased;
  final bool allowClose;
  final String title;
  final String subtitle;

  @override
  ConsumerState<SubscriptionPaywall> createState() => _SubscriptionPaywallState();
}

class _SubscriptionPaywallState extends ConsumerState<SubscriptionPaywall> {
  bool _loading = false;
  bool _statusLoading = true;
  int _selectedPackageIndex = 0;
  SubscriptionStatus? _status;
  UserEntitlements? _entitlements;
  List<ProductDetails> _products = [];
  List<SubscriptionTierPlan> _tierPlans = [];

  // Default store SKUs configured for Apple StoreKit & Google Play
  static const _storeProductIds = {
    'spyce_premium_monthly',
    'spyce_call_pass_1hr',
    'spyce_call_pass_6hr',
  };

  bool get _isActivePremium =>
      (_status?.hasActiveSubscription ?? false) ||
      (_status?.isPremium ?? false) ||
      (_entitlements?.isPremium ?? false);

  StreamSubscription<IAPVerificationResult>? _verificationSub;
  String? _pendingProductId;

  @override
  void initState() {
    super.initState();
    _status = widget.status;
    _entitlements = widget.status?.entitlements;
    _statusLoading = widget.status == null;
    _verificationSub = ref
        .read(iapServiceProvider)
        .verificationStream
        .listen(_onVerificationResult);
    _loadData();
  }

  @override
  void dispose() {
    _verificationSub?.cancel();
    super.dispose();
  }

  /// Store product id for a backend tier plan on this platform.
  String? _storeIdFor(SubscriptionTierPlan plan) {
    final id = Platform.isIOS ? plan.appleProductId : plan.googleProductId;
    return (id != null && id.isNotEmpty) ? id : null;
  }

  /// Match by product id — the store returns products in arbitrary order and
  /// mixes call passes with subscription tiers, so never index by position.
  ProductDetails? _productForPlan(SubscriptionTierPlan plan) {
    final id = _storeIdFor(plan);
    if (id == null) return null;
    for (final p in _products) {
      if (p.id == id) return p;
    }
    return null;
  }

  ProductDetails? get _selectedProduct {
    final idx = _selectedPackageIndex;
    if (_tierPlans.isNotEmpty) {
      if (idx < 0 || idx >= _tierPlans.length) return null;
      return _productForPlan(_tierPlans[idx]);
    }
    if (idx < 0 || idx >= _products.length) return null;
    return _products[idx];
  }

  Future<void> _onVerificationResult(IAPVerificationResult result) async {
    if (_restoring && result.success) _restored = true;
    if (_pendingProductId == null || result.productId != _pendingProductId) {
      return;
    }
    _pendingProductId = null;
    if (!result.success) {
      if (!mounted) return;
      setState(() => _loading = false);
      if (result.usedByOtherAccount) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'This purchase already belongs to another Spyce account. Log in to that account to use it.',
            ),
          ),
        );
      } else if (result.status == PurchaseStatus.pending) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Your payment is still being processed. Premium starts as soon as it is approved.',
            ),
          ),
        );
      } else if (result.status == PurchaseStatus.error) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('The purchase did not go through. You were not charged.'),
          ),
        );
      } else if (
          result.status == PurchaseStatus.purchased) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'We could not confirm your purchase yet. It will be retried automatically.',
            ),
          ),
        );
      }
      return;
    }
    try {
      final access =
          await ref.read(subscriptionAccessProvider.notifier).refresh();
      if (mounted) {
        setState(() {
          if (access.status != null) _status = access.status;
          if (access.entitlements != null) _entitlements = access.entitlements;
        });
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() => _loading = false);
    if (widget.onPurchased != null) {
      await widget.onPurchased!();
    }
  }

  bool _restoring = false;
  bool _restored = false;

  Future<void> _restore() async {
    if (_restoring || _loading) return;
    setState(() {
      _restoring = true;
      _restored = false;
      _loading = true;
    });
    var failed = false;
    try {
      await ref.read(iapServiceProvider).restorePurchases();
      // The store reports results one by one and says nothing when there is
      // nothing to restore, so wait a moment for the server's answer.
      for (var i = 0; i < 16 && !_restored && mounted; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } catch (e) {
      debugPrint('[Paywall] restore failed: $e');
      failed = true;
    }
    if (!mounted) return;
    final access =
        await ref.read(subscriptionAccessProvider.notifier).refresh();
    if (!mounted) return;
    setState(() {
      _restoring = false;
      _loading = false;
      if (access.status != null) _status = access.status;
      if (access.entitlements != null) _entitlements = access.entitlements;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _isActivePremium || _restored
              ? 'Your purchases are restored.'
              : failed
              ? 'Could not reach the store. Please try again.'
              : 'No earlier purchases were found for this store account.',
        ),
      ),
    );
    if (_isActivePremium) await widget.onPurchased?.call();
  }

  Future<void> _loadData() async {
    setState(() => _loading = true);
    try {
      final subRepo = ref.read(subscriptionRepositoryProvider);

      // 1) Refresh shared subscription status + entitlements across all screens
      final access =
          await ref.read(subscriptionAccessProvider.notifier).refresh();
      final freshStatus = access.status;
      final freshEntitlements = access.entitlements;
      if (mounted) {
        setState(() {
          if (freshStatus != null) _status = freshStatus;
          if (freshEntitlements != null) {
            _entitlements = freshEntitlements;
          } else if (freshStatus?.entitlements != null) {
            _entitlements = freshStatus!.entitlements;
          }
          _statusLoading = false;
        });
      }

      if (_isActivePremium) return;

      // 2) Load purchasable plans + store products only when not already active
      final plans = await subRepo.getAvailablePlans();
      if (mounted && plans.isNotEmpty) {
        setState(() {
          _tierPlans = plans;
        });
      }

      final productSkus = <String>{..._storeProductIds};
      for (final plan in plans) {
        if (Platform.isAndroid && plan.googleProductId != null && plan.googleProductId!.isNotEmpty) {
          productSkus.add(plan.googleProductId!);
        } else if (Platform.isIOS && plan.appleProductId != null && plan.appleProductId!.isNotEmpty) {
          productSkus.add(plan.appleProductId!);
        }
      }

      final iap = ref.read(iapServiceProvider);
      final products = await iap.loadProducts(productSkus);
      if (mounted) {
        setState(() {
          _products = products;
        });
      }
    } catch (e) {
      debugPrint('[Paywall] Failed to load store products or tier plans: $e');
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _statusLoading = false;
        });
      }
    }
  }

  Future<void> _handleStorePurchase() async {
    final product = _selectedProduct;
    if (product == null) {
      // Never fall back to a non-store purchase path.
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'This plan is not available from the store right now. Please try again later.',
          ),
        ),
      );
      return;
    }
    setState(() => _loading = true);
    var launched = false;
    try {
      final iap = ref.read(iapServiceProvider);
      _pendingProductId = product.id;
      if (product.id.contains('pass') || product.id.contains('pkg')) {
        launched = await iap.buyPass(product);
      } else {
        launched = await iap.buySubscription(product);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open the store. Please try again.'),
          ),
        );
      }
    } finally {
      // Stay in loading state until verificationStream reports the outcome.
      if (!launched) {
        _pendingProductId = null;
        if (mounted) setState(() => _loading = false);
      }
    }
  }

  Widget _buildActiveSubscriptionView(BuildContext context) {
    final expiresAt = _status?.expiresAt;
    final formattedExpiry = expiresAt != null
        ? DateFormat('d MMM yyyy').format(expiresAt.toLocal())
        : null;
    final rawPlanName = _entitlements?.planName ?? _status?.planName;
    final planLabel =
        (rawPlanName != null &&
            rawPlanName.trim().isNotEmpty &&
            rawPlanName.toLowerCase() != 'basic free')
        ? rawPlanName
        : 'SPYCE Premium';

    return Scaffold(
      backgroundColor: SpyceColors.dark950,
      appBar: AppBar(
        backgroundColor: SpyceColors.dark950,
        title: Text(
          'SPYCE Premium',
          style: GoogleFonts.cookie(
            fontSize: 26,
            fontWeight: FontWeight.w700,
            color: SpyceColors.white,
          ),
        ),
        leading: widget.allowClose
            ? IconButton(
                icon: const Icon(Icons.arrow_back_ios_new, size: 18),
                onPressed: () => Navigator.of(context).maybePop(),
              )
            : null,
        automaticallyImplyLeading: widget.allowClose,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            _buildPremiumCard(
              title: 'Membership',
              children: [
                Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: SpyceColors.flameDim,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: SpyceColors.flame.withValues(alpha: 0.35),
                        ),
                      ),
                      child: const Icon(
                        Icons.workspace_premium_rounded,
                        color: SpyceColors.flameSoft,
                        size: 24,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            planLabel,
                            style: GoogleFonts.dmSans(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: SpyceColors.white,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'All premium benefits are unlocked',
                            style: GoogleFonts.dmSans(
                              fontSize: 12,
                              color: SpyceColors.dark100,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: SpyceColors.teal.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: SpyceColors.teal.withValues(alpha: 0.6),
                        ),
                      ),
                      child: const Text(
                        'ACTIVE',
                        style: TextStyle(
                          color: SpyceColors.teal,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.6,
                        ),
                      ),
                    ),
                  ],
                ),
                if (formattedExpiry != null) ...[
                  const SizedBox(height: 14),
                  const Divider(color: SpyceColors.dark600, height: 1),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Valid until',
                        style: GoogleFonts.dmSans(
                          color: SpyceColors.dark100,
                          fontSize: 13,
                        ),
                      ),
                      Text(
                        formattedExpiry,
                        style: GoogleFonts.dmSans(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: SpyceColors.flameSoft,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
            const SizedBox(height: 4),
            _buildPremiumCard(
              title: 'Included Benefits',
              children: const [
                _Benefit('Unlimited scroll discovery & matches'),
                _Benefit('Priority placement in Discover'),
                _Benefit('Voice & video call access'),
                _Benefit('Incognito Mode & Hide Age'),
              ],
            ),
            if (widget.allowClose) ...[
              const SizedBox(height: 12),
              SpycePrimaryButton(
                label: 'Done',
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPremiumCard({
    required String title,
    required List<Widget> children,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF131316), Color(0xFF09090B)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.18),
          width: 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: SpyceColors.flame.withValues(alpha: 0.26),
            blurRadius: 16,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: GoogleFonts.cookie(
              fontWeight: FontWeight.w700,
              fontSize: 22,
              color: SpyceColors.pinkSoft,
            ),
          ),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_statusLoading) {
      return Scaffold(
        backgroundColor: SpyceColors.dark950.withValues(alpha: 0.96),
        body: const SafeArea(
          child: Center(
            child: CircularProgressIndicator(color: SpyceColors.pink),
          ),
        ),
      );
    }

    if (_isActivePremium) {
      return _buildActiveSubscriptionView(context);
    }

    final s = _status ?? widget.status;
    final price = s?.price;
    final currency = s?.currency ?? 'INR';
    final days = s?.durationDays ?? 30;

    return Scaffold(
      backgroundColor: SpyceColors.dark950.withValues(alpha: 0.96),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              if (widget.allowClose)
                Align(
                  alignment: Alignment.centerRight,
                  child: IconButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.close),
                  ),
                ),
              const SizedBox(height: 12),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const LinearGradient(
                    colors: [SpyceColors.pink, SpyceColors.gold],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: SpyceColors.pink.withValues(alpha: 0.4),
                      blurRadius: 28,
                    ),
                  ],
                ),
                child: const Icon(Icons.workspace_premium, size: 36),
              ),
              const SizedBox(height: 18),
              Text(
                widget.title,
                textAlign: TextAlign.center,
                style: GoogleFonts.dmSans(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                widget.subtitle,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: SpyceColors.dark100,
                  fontSize: 13,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 20),
              _Benefit('Unlimited scroll discovery & matches'),
              _Benefit('Direct Apple & Google Play Store billing'),
              _Benefit('Voice & video call access'),
              const SizedBox(height: 20),

              // Package selection cards
              if (_tierPlans.isNotEmpty) ...[
                Column(
                  children: List.generate(_tierPlans.length, (idx) {
                    final plan = _tierPlans[idx];
                    final isSelected = _selectedPackageIndex == idx;
                    final matchingProduct = _productForPlan(plan);
                    final priceStr = matchingProduct?.price ??
                        (plan.priceDisplay != null
                            ? '${s?.currency ?? 'INR'} ${plan.priceDisplay!.toStringAsFixed(0)}'
                            : '${s?.currency ?? 'INR'} ${plan.durationDays}d');

                    final likesStr = plan.dailyLikesLimit == -1 ? 'Unlimited likes' : '${plan.dailyLikesLimit} likes/day';
                    final audioStr = plan.inChatAudioMinutesPerDay == -1 ? 'Unlimited calls' : '${plan.inChatAudioMinutesPerDay ~/ 60}h voice call';

                    return GestureDetector(
                      onTap: () => setState(() => _selectedPackageIndex = idx),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                        decoration: BoxDecoration(
                          color: isSelected ? SpyceColors.dark800 : SpyceColors.dark900,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: isSelected ? SpyceColors.pink : SpyceColors.dark700,
                            width: isSelected ? 2 : 1,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
                                  color: isSelected ? SpyceColors.pink : SpyceColors.dark400,
                                  size: 20,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Text(
                                        plan.name,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 15,
                                        ),
                                      ),
                                      if (plan.badgeLabel != null && plan.badgeLabel!.isNotEmpty) ...[
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: SpyceColors.pink.withValues(alpha: 0.2),
                                            borderRadius: BorderRadius.circular(6),
                                            border: Border.all(color: SpyceColors.pink, width: 0.5),
                                          ),
                                          child: Text(
                                            plan.badgeLabel!,
                                            style: const TextStyle(
                                              fontSize: 9,
                                              fontWeight: FontWeight.w800,
                                              color: SpyceColors.pink,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                Text(
                                  priceStr,
                                  style: GoogleFonts.dmSans(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                    color: SpyceColors.gold,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Padding(
                              padding: const EdgeInsets.only(left: 30),
                              child: Text(
                                '$likesStr · $audioStr${plan.canHideAge ? ' · Hide Age' : ''}${plan.canUseIncognito ? ' · Ghost Mode' : ''}',
                                style: TextStyle(
                                  color: SpyceColors.dark300,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ),
              ] else if (_products.isNotEmpty) ...[
                Column(
                  children: List.generate(_products.length, (idx) {
                    final p = _products[idx];
                    final isSelected = _selectedPackageIndex == idx;
                    return GestureDetector(
                      onTap: () => setState(() => _selectedPackageIndex = idx),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          color: isSelected ? SpyceColors.dark800 : SpyceColors.dark900,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: isSelected ? SpyceColors.pink : SpyceColors.dark700,
                            width: isSelected ? 2 : 1,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              isSelected ? Icons.check_circle : Icons.radio_button_unchecked,
                              color: isSelected ? SpyceColors.pink : SpyceColors.dark400,
                              size: 20,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    p.title,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                    ),
                                  ),
                                  Text(
                                    p.description,
                                    style: TextStyle(
                                      color: SpyceColors.dark300,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Text(
                              p.price,
                              style: GoogleFonts.dmSans(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: SpyceColors.gold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ),
              ] else ...[
                // Fallback display
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: SpyceColors.dark800,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: SpyceColors.pink.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Column(
                    children: [
                      Text(
                        price != null
                            ? '$currency ${price.toStringAsFixed(0)}'
                            : '1-Month Pass',
                        style: GoogleFonts.dmSans(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          color: SpyceColors.gold,
                        ),
                      ),
                      Text(
                        'for $days days pass',
                        style: const TextStyle(color: SpyceColors.dark100, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],

                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SpycePrimaryButton(
                label: Platform.isIOS
                    ? 'Purchase via Apple Store'
                    : 'Purchase via Google Play',
                loading: _loading,
                icon: Icons.lock_outline,
                onPressed: _handleStorePurchase,
              ),
              const SizedBox(height: 10),
              GestureDetector(
                onTap: _restore,
                child: const Text(
                  'Restore purchases from Apple / Google Play',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: SpyceColors.pink,
                    fontSize: 12,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                'Subscriptions renew automatically until you cancel in your store account.',
                textAlign: TextAlign.center,
                style: TextStyle(color: SpyceColors.dark100, fontSize: 11),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton(
                    onPressed: openTermsOfService,
                    child: const Text('Terms', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: openPrivacyPolicy,
                    child: const Text('Privacy', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Benefit extends StatelessWidget {
  const _Benefit(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          const Icon(Icons.check_circle, color: SpyceColors.teal, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
