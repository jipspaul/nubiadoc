import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:nubia_domain/nubia_domain.dart';

sealed class LabStatsState extends Equatable {
  const LabStatsState();

  @override
  List<Object?> get props => [];
}

final class LabStatsLoading extends LabStatsState {
  const LabStatsLoading();
}

final class LabStatsError extends LabStatsState {
  final String message;

  const LabStatsError(this.message);

  @override
  List<Object?> get props => [message];
}

final class LabStatsLoaded extends LabStatsState {
  final LabStats stats;

  const LabStatsLoaded(this.stats);

  @override
  List<Object?> get props => [stats];
}

/// Écran « Stats labos » (#7163, DP-F19.c ; sélecteur de mois #8972) : coût
/// labo / CA patient / marge agrégés sur un mois choisi, par laboratoire et
/// par praticien. Source : `GET /v1/cabinet/lab-stats?period=YYYY-MM`.
class LabStatsCubit extends Cubit<LabStatsState> {
  LabStatsCubit({required GetCabinetLabStatsUseCase getLabStats})
      : _getLabStats = getLabStats,
        super(const LabStatsLoading());

  final GetCabinetLabStatsUseCase _getLabStats;

  /// Mois affiché par le sélecteur d'en-tête (#8972) — mois courant par
  /// défaut, premier jour du mois (jour/heure ignorés).
  DateTime _selectedMonth = _startOfMonth(DateTime.now());

  static DateTime _startOfMonth(DateTime d) => DateTime(d.year, d.month);

  Future<void> load() async {
    emit(const LabStatsLoading());
    final result = await _getLabStats(period: _periodParam(_selectedMonth));
    result.fold(
      (failure) => emit(LabStatsError(failure.message)),
      (stats) => emit(LabStatsLoaded(stats)),
    );
  }

  /// Change le mois affiché par le sélecteur d'en-tête (#8972) et recharge
  /// les stats sur ce nouveau mois.
  Future<void> changeMonth(DateTime month) async {
    _selectedMonth = _startOfMonth(month);
    await load();
  }
}

String _periodParam(DateTime month) =>
    '${month.year}-${month.month.toString().padLeft(2, '0')}';
