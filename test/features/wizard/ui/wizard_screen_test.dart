// This fork sends no error report (#278, decided on 2026-12-10): the wizard
// no longer asks for consent to them, and nothing waits for that answer.

import 'package:bb_mobile/core/settings/domain/settings_entity.dart';
import 'package:bb_mobile/features/wizard/data/datasource/wizard_local_datasource.dart';
import 'package:bb_mobile/features/wizard/data/repository/wizard_repository_impl.dart';
import 'package:bb_mobile/features/wizard/domain/entity/wizard_choices.dart';
import 'package:bb_mobile/features/wizard/presentation/bloc/wizard_bloc.dart';
import 'package:bb_mobile/features/wizard/ui/screens/wizard_screen.dart';
import 'package:bb_mobile/features/wizard/ui/wizard_app.dart';
import 'package:bb_mobile/generated/l10n/localization.dart';
import 'package:bb_mobile/generated/l10n/localization_en.dart';
import 'package:bb_mobile/generated/l10n/localization_fr.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final languages = {
    Language.unitedStatesEnglish: AppLocalizationsEn(),
    Language.franceFrench: AppLocalizationsFr(),
  };

  for (final MapEntry(key: language, value: loc) in languages.entries) {
    testWidgets('three pages, none asking for error reports, then done '
        '(${language.languageCode})', (tester) async {
      final done = await _pumpWizard(tester, language);

      for (var page = 1; page <= 3; page++) {
        _expectNoConsentQuestion(loc);
        if (page > 1) {
          expect(find.text(loc.wizardPageIndicator(page, 3)), findsOneWidget);
        }
        await tester.tap(
          find.text(page == 3 ? loc.getStartedButton : loc.wizardNextButton),
        );
        await _settle(tester);
      }

      expect(done, hasLength(1));
      expect(done.single.reportingConsent, isNull);
      await _expectNoConsentStaged();
    });

    testWidgets('Skip finishes at once, without asking '
        '(${language.languageCode})', (tester) async {
      final done = await _pumpWizard(tester, language);
      await tester.tap(find.text(loc.wizardNextButton));
      await _settle(tester);

      await tester.tap(find.text(loc.wizardSkipButton));
      await _settle(tester);

      _expectNoConsentQuestion(loc);
      expect(done, hasLength(1));
      expect(done.single.reportingConsent, isNull);
      await _expectNoConsentStaged();
    });
  }
}

Future<List<WizardChoices>> _pumpWizard(
  WidgetTester tester,
  Language language,
) async {
  final done = <WizardChoices>[];
  await tester.pumpWidget(WizardApp(onDone: done.add));
  await tester.pump();
  BlocProvider.of<WizardBloc>(
    tester.element(find.byType(WizardScreen)),
  ).add(WizardEvent.languagePicked(language));
  await _settle(tester);
  return done;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
}

void _expectNoConsentQuestion(AppLocalizations loc) {
  for (final text in [
    loc.wizardMissionTitle,
    loc.wizardMissionBody1,
    loc.wizardMissionBody2,
    loc.wizardMissionQuestion,
    loc.wizardMissionYes,
    loc.wizardMissionNo,
    loc.wizardMissionRequired,
  ]) {
    expect(find.text(text), findsNothing, reason: text);
  }
}

/// What `ApplyPendingWizardChoicesUsecase` will flush at the next start:
/// nothing about error reports, so a consent stored before stays as it was
/// (and sends nothing, the DSN being empty).
Future<void> _expectNoConsentStaged() async {
  final staged = await WizardRepositoryImpl(
    WizardLocalDatasourceImpl(),
  ).readPending();
  expect(staged?.reportingConsent, isNull);
  expect(
    staged?.touched ?? const {},
    isNot(contains(WizardField.reportingConsent)),
  );
}
