import 'package:flutter_test/flutter_test.dart';
import 'package:spyce/core/utils/content_safety_validator.dart';

void main() {
  const allowed = [
    'the sky snow is pretty',
    'my ex texted me on whatsapp last night',
    'I love big snaps of the sky and pigs',
    'We watched a documentary about genocide',
    'the lynching museum made me cry',
    'I am 24 and he is 31',
    'I still cry about it... every. single. day',
  ];
  const refused = [
    'add me on snap',
    'my insta is cool_girl',
    'ig: cool.girl',
    'call 98765 43210',
    'write to me@example.com',
    'w.h.a.t.s.a.p.p me',
    'k.y.s now',
    'see www.example.com',
    'join isis',
  ];

  for (final text in allowed) {
    test('allows "$text"', () => expect(ContentSafetyValidator.validate(text), isNull));
  }
  for (final text in refused) {
    test('refuses "$text"', () => expect(ContentSafetyValidator.validate(text), isNotNull));
  }
}
