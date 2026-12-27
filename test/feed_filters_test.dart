import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/core/network/api_client.dart';
import 'package:spyce/core/network/api_exception.dart';
import 'package:spyce/data/repositories/api_repositories.dart';

class _FakeApi implements ApiClient {
  Map<String, dynamic>? query;

  @override
  Future<T> get<T>(
    String path, {
    Map<String, dynamic>? query,
    T Function(dynamic data)? parser,
  }) async {
    this.query = query;
    return <String, dynamic>{'results': <dynamic>[]} as T;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<Map<String, dynamic>> sent(Map<String, dynamic> filters) async {
    final api = _FakeApi();
    await FeedRepository(api).getFeed(filters: filters);
    return api.query!;
  }

  test('one changed end of the age range sends both ends', () async {
    final query = await sent({'min_age': 18, 'max_age': 40});
    expect(query['min_age'], 18);
    expect(query['max_age'], 40);
    expect(query.containsKey('any_age'), isFalse);
  });

  test('full age range is sent when the saved preference is narrower', () async {
    final wide = {'min_age': 18, 'max_age': 100};
    expect((await sent({...wide, 'any_age': true}))['any_age'], isTrue);
    expect((await sent(wide)).containsKey('any_age'), isFalse);
  });

  test('only a missing subscription opens the paywall', () {
    ApiException error(int status, {String message = 'No', String? code}) =>
        ApiException(message: message, statusCode: status, code: code);
    expect(error(403).isSubscriptionRequired, isFalse);
    expect(
      error(500, message: 'Subscription service down').isSubscriptionRequired,
      isFalse,
    );
    expect(error(402).isSubscriptionRequired, isTrue);
    expect(
      error(403, code: 'subscription_required').isSubscriptionRequired,
      isTrue,
    );
  });
}
