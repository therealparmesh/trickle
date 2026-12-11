import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/constants.dart';
import '../presentation/widgets/design_system.dart';

abstract final class TrickleFonts {
  static const ui = 'SpaceGrotesk';
  static const display = 'ChakraPetch';
}

abstract final class TrickleTheme {
  static const _tabLabelStyle = TextStyle(
    fontFamily: TrickleFonts.ui,
    fontSize: 14,
    height: 1.25,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
  );

  static final ThemeData dark = _buildDark();

  static ThemeData _buildDark() {
    final scheme =
        ColorScheme.fromSeed(
          seedColor: AppConstants.cyan,
          brightness: Brightness.dark,
          surface: AppConstants.surface,
          error: AppConstants.danger,
        ).copyWith(
          primary: AppConstants.cyan,
          secondary: AppConstants.magenta,
          tertiary: AppConstants.acid,
          surface: AppConstants.surface,
          onSurface: AppConstants.primaryText,
          onPrimary: AppConstants.background,
          onSecondary: AppConstants.background,
          onTertiary: AppConstants.background,
          outline: AppConstants.secondaryText.withValues(alpha: 0.34),
        );
    final base = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: AppConstants.background,
      visualDensity: VisualDensity.standard,
      fontFamily: TrickleFonts.ui,
    );
    return base.copyWith(
      appBarTheme: const AppBarTheme(
        backgroundColor: AppConstants.background,
        surfaceTintColor: Colors.transparent,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: kToolbarHeight,
        titleSpacing: AppSpacing.lg,
        titleTextStyle: TextStyle(
          color: AppConstants.primaryText,
          fontFamily: TrickleFonts.display,
          fontSize: 22,
          height: 1.25,
          fontWeight: FontWeight.w600,
          letterSpacing: 0,
        ),
      ),
      textTheme: base.textTheme
          .apply(
            bodyColor: AppConstants.primaryText,
            displayColor: AppConstants.primaryText,
          )
          .copyWith(
            displaySmall: const TextStyle(
              fontFamily: TrickleFonts.display,
              fontSize: 36,
              height: 1.25,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
            headlineMedium: const TextStyle(
              fontFamily: TrickleFonts.display,
              fontSize: 26,
              height: 1.25,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
            titleLarge: const TextStyle(
              fontFamily: TrickleFonts.display,
              fontSize: 20,
              height: 1.25,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
            ),
            titleMedium: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 16,
              height: 1.25,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
            ),
            titleSmall: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 14,
              height: 1.25,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
            ),
            bodyLarge: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 16,
              height: 1.5,
              fontWeight: FontWeight.w400,
              letterSpacing: 0,
            ),
            bodyMedium: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 14,
              height: 1.25,
              fontWeight: FontWeight.w400,
              letterSpacing: 0,
            ),
            bodySmall: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 12,
              height: 1.25,
              fontWeight: FontWeight.w400,
              letterSpacing: 0,
            ),
            labelLarge: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 14,
              height: 1.25,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
            labelMedium: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 12,
              height: 1.25,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
            labelSmall: const TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 10,
              height: 1.25,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
          ),
      inputDecorationTheme: InputDecorationTheme(
        contentPadding: const EdgeInsets.all(AppSpacing.lg),
        helperMaxLines: 4,
        errorMaxLines: 4,
        filled: true,
        fillColor: AppConstants.elevated,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(4),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(4),
          borderSide: const BorderSide(color: AppConstants.hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(4),
          borderSide: const BorderSide(color: AppConstants.cyan),
        ),
        labelStyle: const TextStyle(color: AppConstants.secondaryText),
      ),
      chipTheme: base.chipTheme.copyWith(
        backgroundColor: AppConstants.surface,
        selectedColor: AppConstants.cyan.withValues(alpha: 0.12),
        side: const BorderSide(color: AppConstants.hairline),
        shape: const CutCornerBorder(cut: AppCuts.small),
      ),
      segmentedButtonTheme: const SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStatePropertyAll(AppConstants.surface),
          foregroundColor: WidgetStatePropertyAll(AppConstants.secondaryText),
          side: WidgetStatePropertyAll(
            BorderSide(color: AppConstants.hairline),
          ),
          shape: WidgetStatePropertyAll(CutCornerBorder(cut: AppCuts.small)),
          textStyle: WidgetStatePropertyAll(
            TextStyle(
              fontFamily: TrickleFonts.ui,
              fontSize: 14,
              height: 1.25,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
          ),
          minimumSize: WidgetStatePropertyAll(Size.square(AppSizes.control)),
          visualDensity: VisualDensity.standard,
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          foregroundColor: AppConstants.background,
          backgroundColor: AppConstants.cyan,
          minimumSize: const Size.square(AppSizes.control),
          padding: AppInsets.button,
          iconSize: AppSizes.smallIcon,
          shape: const CutCornerBorder(cut: AppCuts.small),
          textStyle: const TextStyle(
            fontFamily: TrickleFonts.ui,
            fontWeight: FontWeight.w700,
            letterSpacing: 0,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.square(AppSizes.control),
          padding: AppInsets.button,
          iconSize: AppSizes.smallIcon,
          shape: const CutCornerBorder(cut: AppCuts.small),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size.square(AppSizes.control),
          iconSize: AppSizes.smallIcon,
          padding: const EdgeInsets.all(AppSpacing.sm),
          shape: const CutCornerBorder(cut: AppCuts.small),
        ),
      ),
      iconButtonTheme: const IconButtonThemeData(
        style: ButtonStyle(
          minimumSize: WidgetStatePropertyAll(Size.square(AppSizes.control)),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return AppConstants.secondaryText.withValues(alpha: 0.45);
          }
          return states.contains(WidgetState.selected)
              ? AppConstants.background
              : AppConstants.primaryText;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return AppConstants.hairline.withValues(alpha: 0.55);
          }
          return states.contains(WidgetState.selected)
              ? AppConstants.cyan
              : AppConstants.elevated;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          return states.contains(WidgetState.selected)
              ? AppConstants.cyan
              : AppConstants.hairline;
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: AppConstants.elevated,
        contentTextStyle: const TextStyle(
          color: AppConstants.primaryText,
          fontFamily: TrickleFonts.ui,
        ),
        shape: const CutCornerBorder(cut: AppCuts.medium),
        behavior: SnackBarBehavior.floating,
      ),
      dividerTheme: const DividerThemeData(
        color: AppConstants.hairline,
        thickness: 1,
        space: 1,
      ),
      dialogTheme: DialogThemeData(
        titleTextStyle: const TextStyle(
          fontFamily: TrickleFonts.display,
          fontSize: 20,
          height: 1.25,
          fontWeight: FontWeight.w600,
          color: AppConstants.primaryText,
        ),
        backgroundColor: AppConstants.surface,
        surfaceTintColor: Colors.transparent,
        shape: const CutCornerBorder(
          cut: AppCuts.large,
          side: BorderSide(color: AppConstants.hairline),
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: AppConstants.surface,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        dragHandleColor: AppConstants.hairline,
        shape: CutCornerBorder(cut: AppCuts.large),
        clipBehavior: Clip.antiAlias,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: AppConstants.elevated,
        surfaceTintColor: Colors.transparent,
        shape: const CutCornerBorder(
          cut: AppCuts.small,
          side: BorderSide(color: AppConstants.hairline),
        ),
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: AppConstants.cyan,
        linearTrackColor: AppConstants.hairline,
      ),
      searchBarTheme: SearchBarThemeData(
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: AppSpacing.md),
        ),
        elevation: const WidgetStatePropertyAll(0),
        backgroundColor: const WidgetStatePropertyAll(AppConstants.surface),
        side: const WidgetStatePropertyAll(
          BorderSide(color: AppConstants.hairline),
        ),
        shape: const WidgetStatePropertyAll(
          CutCornerBorder(cut: AppCuts.medium),
        ),
        hintStyle: const WidgetStatePropertyAll(
          TextStyle(color: AppConstants.secondaryText),
        ),
      ),
      tabBarTheme: const TabBarThemeData(
        indicatorColor: AppConstants.cyan,
        labelColor: AppConstants.cyan,
        unselectedLabelColor: AppConstants.secondaryText,
        dividerColor: Colors.transparent,
        labelStyle: _tabLabelStyle,
        unselectedLabelStyle: _tabLabelStyle,
      ),
      listTileTheme: const ListTileThemeData(
        contentPadding: EdgeInsets.symmetric(horizontal: AppSpacing.lg),
        titleTextStyle: TextStyle(
          fontFamily: TrickleFonts.ui,
          fontSize: 16,
          height: 1.25,
          fontWeight: FontWeight.w600,
        ),
        iconColor: AppConstants.secondaryText,
        textColor: AppConstants.primaryText,
        minVerticalPadding: AppSpacing.sm,
        horizontalTitleGap: AppSpacing.md,
        minLeadingWidth: AppSizes.icon,
        subtitleTextStyle: TextStyle(
          color: AppConstants.secondaryText,
          fontSize: 12,
          height: 1.25,
        ),
      ),
    );
  }
}

final class AdaptiveAppChrome extends StatelessWidget {
  const AdaptiveAppChrome({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final titleStyle =
        theme.appBarTheme.titleTextStyle ?? theme.textTheme.titleLarge;
    final scaledTitleHeight =
        MediaQuery.textScalerOf(context).scale(titleStyle?.fontSize ?? 22) *
        (titleStyle?.height ?? 1.2);
    final toolbarHeight = math.max(
      kToolbarHeight,
      scaledTitleHeight + AppSpacing.lg,
    );
    return Theme(
      data: theme.copyWith(
        appBarTheme: theme.appBarTheme.copyWith(toolbarHeight: toolbarHeight),
      ),
      child: child,
    );
  }
}
