import 'package:flutter_test/flutter_test.dart';
import 'package:iap_kit_example/main.dart';
import 'package:iap_kit_flutter/iap_kit_flutter.dart';

void main() {
  testWidgets(
    'Centralized paywall trigger displays store-compliant plans, unlocks entitlement, and updates IapEntitlementGate',
    (WidgetTester tester) async {
      await tester.pumpWidget(const IapExampleApp());
      await tester.pumpAndSettle();

      expect(find.text('Flutter IAP Kit Demo'), findsOneWidget);
      expect(find.text('FREE TIER'), findsOneWidget);
      expect(find.text('Open Gated Pro Feature'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('Pro Analytics Locked'), 150);
      expect(find.text('Pro Analytics Locked'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('Open Gated Pro Feature'), -150);
      await tester.ensureVisible(find.text('Open Gated Pro Feature'));
      await tester.tap(find.text('Open Gated Pro Feature'));
      await tester.pumpAndSettle();

      // Store-compliant paywall copy, benefits, savings badge, legal links, and disclosure.
      final paywall = find.byType(IapPaywallView);
      expect(paywall, findsOneWidget);
      expect(
        find.descendant(of: paywall, matching: find.text('Upgrade to Pro')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paywall, matching: find.text('Offline Mode')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paywall, matching: find.text('Pro Monthly')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paywall, matching: find.text('Pro Yearly')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paywall, matching: find.text('Save 25%')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paywall, matching: find.text('Terms of Service')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: paywall, matching: find.text('Privacy Policy')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: paywall,
          matching: find.textContaining('processed securely via Paystack'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: paywall,
          matching: find.textContaining('automatically renews at USD 9.99 per month'),
        ),
        findsOneWidget,
      );

      // Complete subscription via docked Paywall CTA (userEmailProvider pre-fills email).
      await tester.tap(
        find.descendant(
          of: paywall,
          matching: find.text('Subscribe for USD 9.99 / month'),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pumpAndSettle();

      // Paywall auto-closes, Pro entitlement & IapEntitlementGate unlock, and callback fires.
      expect(find.text('Upgrade to Pro'), findsNothing);

      await tester.scrollUntilVisible(find.text('PRO ACTIVE'), -150);
      expect(find.text('PRO ACTIVE'), findsOneWidget);

      await tester.scrollUntilVisible(find.text('Pro Analytics Unlocked'), 150);
      expect(find.text('Pro Analytics Unlocked'), findsOneWidget);

      // Verify storefront product list also still includes consumable coin pack.
      await tester.scrollUntilVisible(find.text('100 Coins Pack'), 200);
      expect(find.text('100 Coins Pack'), findsOneWidget);

      // Verify centralized trigger onGranted callback logged at bottom of ListView.
      await tester.scrollUntilVisible(
        find.text('Unlocked gated Pro feature!'),
        200,
      );
      expect(find.text('Unlocked gated Pro feature!'), findsWidgets);
    },
  );
}
