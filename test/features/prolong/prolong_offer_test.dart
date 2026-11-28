import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/prolong/prolong_offer.dart';

/// T-028, ответ владельца 28.11: «Продлить» — когда осталось 3 дня и меньше или срок истёк.
void main() {
  final now = DateTime(2026, 11, 28, 12);

  bool offered(Duration left) => prolongOffered(now.add(left), now);

  test('threshold is 3 days', () {
    expect(kProlongOfferDays, 3);
  });

  test('expired — offered, however long ago it ended', () {
    expect(offered(const Duration(minutes: -1)), isTrue);
    expect(offered(const Duration(hours: -5)), isTrue);
    expect(offered(const Duration(days: -2)), isTrue);
    expect(offered(const Duration(days: -400)), isTrue);
  });

  test('3 days and less — offered', () {
    expect(offered(Duration.zero), isTrue);
    expect(offered(const Duration(hours: 5)), isTrue);
    expect(offered(const Duration(days: 1)), isTrue);
    expect(offered(const Duration(days: 2, hours: 23)), isTrue);
    expect(offered(const Duration(days: 3)), isTrue);
  });

  test('more than 3 days — not offered', () {
    expect(offered(const Duration(days: 4)), isFalse);
    expect(offered(const Duration(days: 7)), isFalse);
    expect(offered(const Duration(days: 25)), isFalse);
    expect(offered(const Duration(days: 365)), isFalse);
  });

  test('the day count is the one the "Срок" row shows: "3 days" still gets the button, "4 days" does not', () {
    // Строка «Срок» берёт `Duration.inDays` (остаток отбрасывается): 3 дня 23 часа — «3 дня».
    const left = Duration(days: 3, hours: 23);
    expect(left.inDays, 3);
    expect(offered(left), isTrue);
    const more = Duration(days: 4, hours: 1);
    expect(more.inDays, 4);
    expect(offered(more), isFalse);
  });

  test('unlimited subscription (expire sentinel from the parser) — not offered', () {
    final unlimited = DateTime.fromMillisecondsSinceEpoch(ProfileParser.infiniteTimeThreshold * 1000);
    expect(prolongOffered(unlimited, now), isFalse);
  });
}
