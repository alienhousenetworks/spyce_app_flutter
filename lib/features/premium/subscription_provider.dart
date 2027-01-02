import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';

class SubscriptionAccessState {
  final SubscriptionStatus? status;
  final UserEntitlements? entitlements;
  final bool loading;

  const SubscriptionAccessState({
    this.status,
    this.entitlements,
    this.loading = false,
  });

  bool get isPremium =>
      (status?.hasActiveSubscription ?? false) ||
      (status?.isPremium ?? false) ||
      (entitlements?.isPremium ?? false);

  // These settings are premium-wide benefits. The backend may still return
  // older or plan-specific feature flags, so use the resolved premium status
  // to keep active subscribers from seeing the controls as locked.
  bool get canUseIncognito => isPremium;
  bool get canHideAge => isPremium;
  bool get canMakeCalls => isPremium;
  bool get canSeeWhoLiked => entitlements?.canSeeWhoLiked ?? isPremium;

  SubscriptionAccessState copyWith({
    SubscriptionStatus? status,
    UserEntitlements? entitlements,
    bool? loading,
  }) =>
      SubscriptionAccessState(
        status: status ?? this.status,
        entitlements: entitlements ?? this.entitlements,
        loading: loading ?? this.loading,
      );
}

class SubscriptionNotifier extends StateNotifier<SubscriptionAccessState> {
  final SubscriptionRepository _repo;

  SubscriptionNotifier(this._repo) : super(const SubscriptionAccessState());

  Future<SubscriptionAccessState> refresh() async {
    state = state.copyWith(loading: true);
    SubscriptionStatus? status;
    UserEntitlements? entitlements;
    await Future.wait([
      _repo.getStatus().then<void>((s) => status = s).catchError((Object _) {}),
      _repo
          .getEntitlements()
          .then<void>((e) => entitlements = e)
          .catchError((Object _) {}),
    ]);
    state = SubscriptionAccessState(
      status: status ?? state.status,
      entitlements: entitlements ?? state.entitlements,
      loading: false,
    );
    return state;
  }
}

final subscriptionAccessProvider =
    StateNotifierProvider<SubscriptionNotifier, SubscriptionAccessState>(
  (ref) => SubscriptionNotifier(ref.watch(subscriptionRepositoryProvider)),
);
