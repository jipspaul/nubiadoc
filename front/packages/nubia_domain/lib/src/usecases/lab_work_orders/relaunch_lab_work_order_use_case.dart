import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/repositories/lab_work_orders_repository.dart';

/// Relance manuelle du labo sur un bon en retard (#8694).
class RelaunchLabWorkOrderUseCase {
  final LabWorkOrdersRepository _repository;

  const RelaunchLabWorkOrderUseCase(this._repository);

  Future<Either<Failure, String>> call(String orderId) =>
      _repository.relaunch(orderId);
}
