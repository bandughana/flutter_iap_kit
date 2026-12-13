import 'package:iap_kit_core/iap_kit_core.dart';

import '../models.dart';
import 'paywall_config.dart';

/// Parsed representation of an ISO 8601 duration (for example `P1M`, `P7D`).
class IapParsedBillingPeriod {
  /// Creates a parsed billing period.
  const IapParsedBillingPeriod(this.count, this.unit);

  /// Unit multiplier (`>= 1`).
  final int count;

  /// Canonical unit: `'hour'`, `'day'`, `'week'`, `'month'`, or `'year'`.
  final String unit;
}

/// Human-readable formatting and savings calculations derived from store ISO
/// 8601 billing durations and pricing phases.
abstract final class IapBillingPeriodFormatter {
  static final _isoPattern = RegExp(
    r'^P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H))?$',
  );

  /// Parses an ISO 8601 duration string into `(count, unit)`, or returns
  /// `null` when unrecognized.
  static IapParsedBillingPeriod? parse(String? isoPeriod) {
    if (isoPeriod == null || isoPeriod.isEmpty) return null;
    final match = _isoPattern.firstMatch(isoPeriod.trim().toUpperCase());
    if (match == null) return null;

    final years = int.tryParse(match.group(1) ?? '');
    final months = int.tryParse(match.group(2) ?? '');
    final weeks = int.tryParse(match.group(3) ?? '');
    final days = int.tryParse(match.group(4) ?? '');
    final hours = int.tryParse(match.group(5) ?? '');

    if (years != null && years > 0) {
      return IapParsedBillingPeriod(years, 'year');
    }
    if (months != null && months > 0) {
      return IapParsedBillingPeriod(months, 'month');
    }
    if (weeks != null && weeks > 0) {
      return IapParsedBillingPeriod(weeks, 'week');
    }
    if (days != null && days > 0) {
      return IapParsedBillingPeriod(days, 'day');
    }
    if (hours != null && hours > 0) {
      return IapParsedBillingPeriod(hours, 'hour');
    }
    return null;
  }

  /// Human-readable period noun (for example `'month'`, `'year'`, `'7 days'`,
  /// `'3 months'`).
  static String? periodNoun(String? isoPeriod, {int cycles = 1}) {
    final parsed = parse(isoPeriod);
    if (parsed == null) return null;
    final total = parsed.count * (cycles > 0 ? cycles : 1);
    if (total == 1) return parsed.unit;
    return '$total ${parsed.unit}s';
  }

  /// Compact slash suffix for prices (for example `'/ month'`, `'/ year'`,
  /// `'/ 3 months'`). Returns `''` when [isoPeriod] is unknown.
  static String perPeriodSuffix(String? isoPeriod) {
    final noun = periodNoun(isoPeriod);
    if (noun == null) return '';
    return ' / $noun';
  }

  /// Billing cadence label for plan cards (for example `'Billed monthly'`,
  /// `'Billed annually'`, `'Billed every 3 months'`).
  static String? billingCycleSummary(String? isoPeriod) {
    final parsed = parse(isoPeriod);
    if (parsed == null) return null;
    if (parsed.count == 1) {
      return switch (parsed.unit) {
        'hour' => 'Billed hourly',
        'day' => 'Billed daily',
        'week' => 'Billed weekly',
        'month' => 'Billed monthly',
        'year' => 'Billed annually',
        _ => 'Billed every ${parsed.unit}',
      };
    }
    return 'Billed every ${parsed.count} ${parsed.unit}s';
  }

  /// Approximate days for an ISO 8601 period (used for sorting & savings math).
  static double? approximateDays(String? isoPeriod) {
    final parsed = parse(isoPeriod);
    if (parsed == null) return null;
    return switch (parsed.unit) {
      'hour' => parsed.count / 24.0,
      'day' => parsed.count.toDouble(),
      'week' => parsed.count * 7.0,
      'month' => parsed.count * (365.0 / 12.0),
      'year' => parsed.count * 365.0,
      _ => null,
    };
  }

  /// Computes normalized per-month cost for savings comparisons.
  static double? approximateMonthlyPrice(double rawPrice, String? isoPeriod) {
    final days = approximateDays(isoPeriod);
    if (days == null || days <= 0) return null;
    return rawPrice / (days / (365.0 / 12.0));
  }

  /// Returns percentage saved (5..95) comparing [plan] against [baseline], or
  /// `null` when currencies don't match or [plan] is not materially cheaper.
  static int? savingsPercent({
    required IapProduct plan,
    required IapProduct baseline,
    String? planPeriodOverride,
    String? baselinePeriodOverride,
  }) {
    if (plan.type != ProductType.subscription ||
        baseline.type != ProductType.subscription) {
      return null;
    }
    final pRaw = plan.rawPrice;
    final bRaw = baseline.rawPrice;
    if (pRaw == null || bRaw == null || pRaw <= 0 || bRaw <= 0) return null;
    if (plan.currencyCode == null ||
        baseline.currencyCode == null ||
        plan.currencyCode != baseline.currencyCode) {
      return null;
    }

    final pMonthly = approximateMonthlyPrice(
      pRaw,
      planPeriodOverride ?? plan.billingPeriod,
    );
    final bMonthly = approximateMonthlyPrice(
      bRaw,
      baselinePeriodOverride ?? baseline.billingPeriod,
    );
    if (pMonthly == null || bMonthly == null || bMonthly <= pMonthly) {
      return null;
    }
    final pct = ((1.0 - (pMonthly / bMonthly)) * 100.0).round();
    if (pct < 5 || pct > 95) return null;
    return pct;
  }

  /// Formats introductory/free-trial conversion terms when [introPhases] exist
  /// (for example `'7-day free trial, then \$9.99 / month'`).
  static String? introOfferSummary(
    List<IapPricingPhase> introPhases, {
    required String recurringPrice,
    String? recurringPeriod,
  }) {
    if (introPhases.isEmpty) return null;
    final first = introPhases.first;
    final cycles = first.billingCycleCount > 0 ? first.billingCycleCount : 1;
    final durationNoun = periodNoun(first.billingPeriod, cycles: cycles);
    final durationAdjective = periodAdjective(
      first.billingPeriod,
      cycles: cycles,
    );
    final recurringSuffix = perPeriodSuffix(recurringPeriod);

    if (first.isFreeTrial) {
      final trialLabel = durationAdjective != null
          ? '$durationAdjective free trial'
          : 'Free trial';
      return '$trialLabel, then $recurringPrice$recurringSuffix';
    }

    final introSuffix = perPeriodSuffix(first.billingPeriod);
    if (durationNoun != null) {
      return '${first.formattedPrice}$introSuffix for $durationNoun, '
          'then $recurringPrice$recurringSuffix';
    }
    return '${first.formattedPrice}$introSuffix introductory offer, '
        'then $recurringPrice$recurringSuffix';
  }

  /// Hyphenated period adjective (for example `'7-day'`, `'1-month'`).
  static String? periodAdjective(String? isoPeriod, {int cycles = 1}) {
    final parsed = parse(isoPeriod);
    if (parsed == null) return null;
    final total = parsed.count * (cycles > 0 ? cycles : 1);
    return '$total-${parsed.unit}';
  }
}

/// Generates transparent, store-compliant renewal and purchase disclosures
/// tailored to App Store (StoreKit), Google Play Billing, and Paystack.
abstract final class IapBillingTermsBuilder {
  /// Builds full disclosure text for [product] (and optional [offer]) based on
  /// its store, product type, pricing phases, and optional copy overrides.
  static String disclosureFor({
    required IapProduct product,
    IapSubscriptionOffer? offer,
    IapPlanDisplayConfig? planConfig,
    String? appName,
    String? customDisclosure,
  }) {
    final parts = <String>[];
    final planName = planConfig?.displayName ?? product.title;
    final effectivePeriod = offer?.recurringBillingPeriod ??
        product.billingPeriod ??
        planConfig?.fallbackBillingPeriod;
    final recurringPrice = offer?.recurringPrice ?? product.price;
    final periodNoun = IapBillingPeriodFormatter.periodNoun(effectivePeriod);
    final cycleSummary = IapBillingPeriodFormatter.billingCycleSummary(
      effectivePeriod,
    );
    final phases = (offer != null && offer.introductoryPhases.isNotEmpty)
        ? offer.introductoryPhases
        : product.introductoryPhases;
    final introSummary = IapBillingPeriodFormatter.introOfferSummary(
      phases,
      recurringPrice: recurringPrice,
      recurringPeriod: effectivePeriod,
    );

    final subject =
        appName != null && appName.isNotEmpty ? '$appName — $planName' : planName;

    switch (product.type) {
      case ProductType.subscription:
        final pricePhrase = periodNoun != null
            ? '$recurringPrice per $periodNoun'
            : recurringPrice;
        final cadence = cycleSummary != null ? ' ($cycleSummary)' : '';
        final baseTerms = introSummary != null
            ? '$subject includes $introSummary$cadence unless canceled.'
            : '$subject costs $pricePhrase$cadence.';

        final storeSpecific = switch (product.store) {
          IapStore.appStore =>
            'Payment is charged to your Apple ID account at confirmation of '
                'purchase (or at the end of any free trial). Subscriptions '
                'automatically renew at the recurring rate unless auto-renew is '
                'turned off at least 24 hours before the end of the current '
                'billing period. Manage or cancel anytime in your Apple Account '
                'Settings.',
          IapStore.googlePlay =>
            'Payment is charged through Google Play. This subscription '
                'automatically renews at $pricePhrase until canceled. You can '
                'manage or cancel anytime in Google Play Subscriptions; your '
                'access continues until the end of the current billing period.',
          IapStore.paystack =>
            'Payments are processed securely via Paystack. Your subscription '
                'automatically renews at $pricePhrase until canceled. You can '
                'cancel auto-renewal anytime using Manage Subscription, and your '
                'access continues through the end of the paid period.',
        };
        parts.add('$baseTerms $storeSpecific');

      case ProductType.nonConsumable:
        final restoreNote = product.store == IapStore.paystack
            ? 'Linked to your account on the server across Web and Desktop.'
            : 'Purchases can be restored on the same account via Restore Purchases.';
        parts.add(
          '$subject is a one-time purchase of $recurringPrice that grants '
          'lifetime access with no recurring fees. $restoreNote',
        );

      case ProductType.consumable:
        final grant = product.definition.credits;
        final creditText = grant != null
            ? '${grant.amount} ${grant.currency}'
            : 'consumable credits';
        parts.add(
          '$subject is a one-time, non-recurring purchase of $recurringPrice '
          'that adds $creditText to your account balance once verified. '
          'Consumable credits are not restored across devices once consumed.',
        );
    }

    if (planConfig?.extraTerms != null &&
        planConfig!.extraTerms!.trim().isNotEmpty) {
      parts.add(planConfig.extraTerms!.trim());
    }
    if (customDisclosure != null && customDisclosure.trim().isNotEmpty) {
      parts.add(customDisclosure.trim());
    }

    return parts.join('\n\n');
  }
}
