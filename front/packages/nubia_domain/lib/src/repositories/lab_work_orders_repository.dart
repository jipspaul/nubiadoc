import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/entities/lab_price_list_item.dart';
import 'package:nubia_domain/src/entities/lab_work_order.dart';
import 'package:nubia_domain/src/entities/today_lab_work_order.dart';

abstract class LabWorkOrdersRepository {
  /// GET /v1/cabinet/lab-work-orders (#4149), du plus récent au plus ancien.
  Future<Either<Failure, List<LabWorkOrder>>> listOrders();

  /// GET /v1/cabinet/lab-work-orders/today (#7208) : bons dont le RDV de pose
  /// tombe aujourd'hui ou demain, triés par heure de RDV.
  Future<Either<Failure, List<TodayLabWorkOrder>>> todayOrders();

  /// PATCH /v1/cabinet/lab-work-orders/:id (#4149). Renvoie le nouveau statut.
  Future<Either<Failure, String>> updateStatus(String orderId, String status);

  /// POST /v1/cabinet/lab-work-orders/:id/relaunch (#8694). Renvoie
  /// l'horodatage de la relance.
  Future<Either<Failure, String>> relaunch(String orderId);

  /// POST /v1/cabinet/lab-work-orders (#8031). Renvoie l'id du bon créé.
  Future<Either<Failure, String>> createOrder({
    required String patientId,
    required String labName,
    required int purchasePriceCents,
    String? expectedReturnAt,
  });

  /// GET /v1/cabinet/lab-price-list (#7163, DP-F19.c) : grille tarifaire du
  /// cabinet, triée par labo puis libellé — pour la sélection d'un produit à
  /// la commande (prix pré-rempli).
  Future<Either<Failure, List<LabPriceListItem>>> listPriceList();
}
