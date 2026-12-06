import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/back_or_home_leading.dart';
import 'notification_route_resolver.dart';
import 'notifications_bloc.dart';
import 'notifications_event.dart';
import 'notifications_state.dart';

/// Libellé affiché pour la facette sélectionnée dans le message d'état
/// vide inline (#8357) — même ordre/libellés que les puces de
/// `_NotificationsContentState._facets`.
String _facetLabel(NotificationType facet) => switch (facet) {
      NotificationType.appointment => 'Rendez-vous',
      NotificationType.document => 'Documents',
      NotificationType.payment => 'Paiements',
      NotificationType.message || NotificationType.other => 'Autres',
    };

/// En-tête de l'onglet Notifications : titre, sous-titre "N non lues" et
/// action « Tout marquer lu ».
///
/// Doit être placée dans un [BlocProvider<NotificationsBloc>].
class NotificationsAppBar extends StatelessWidget
    implements PreferredSizeWidget {
  const NotificationsAppBar({super.key});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<NotificationsBloc, NotificationsState>(
      builder: (context, state) {
        final unreadCount = state is NotificationsLoaded
            ? state.unreadTotal ?? state.unreadCount
            : null;
        return AppBar(
          leading: backOrHomeLeading(context),
          titleSpacing: 0,
          title: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Notifications',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                overflow: TextOverflow.ellipsis,
              ),
              if (unreadCount != null)
                Text(
                  '$unreadCount ${pluralize(unreadCount, 'non lue')}',
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: NubiaColors.n500,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
          actions: [
            if (unreadCount != null && unreadCount > 0)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: TextButton.icon(
                  onPressed: () => context.read<NotificationsBloc>().add(
                    const NotificationMarkAllReadRequested(),
                  ),
                  icon: const Icon(
                    Icons.done_all,
                    color: NubiaColors.brand700,
                  ),
                  label: const Text(
                    'Tout marquer lu',
                    style: TextStyle(
                      color: NubiaColors.brand700,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Page inbox des notifications patient.
///
/// Doit être placée dans un [BlocProvider<NotificationsBloc>].
class NotificationsPage extends StatelessWidget {
  const NotificationsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocListener<NotificationsBloc, NotificationsState>(
      listenWhen: (_, current) =>
          current is NotificationsLoaded && current.actionError != null,
      listener: (context, state) {
        if (state is NotificationsLoaded && state.actionError != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.actionError!)),
          );
        }
      },
      child: BlocBuilder<NotificationsBloc, NotificationsState>(
        builder: (context, state) => switch (state) {
          NotificationsInitial() ||
          NotificationsLoading() ||
          // Ce bloc-ci ne pagine jamais que la liste complète (#7102) : cet
          // état n'appartient qu'à l'instance dédiée à la pastille de
          // l'accueil, jamais à celle de cette page.
          NotificationsUnreadCountLoaded() => const Center(
            key: Key('notifications_loading'),
            child: CircularProgressIndicator(),
          ),
          NotificationsError(:final message) => NubiaErrorWidget(
            key: const Key('notifications_error'),
            message: message,
            onRetry: () => context.read<NotificationsBloc>().add(
              const NotificationsLoadRequested(),
            ),
          ),
          NotificationsEmpty() => const NubiaEmptyState(
            key: Key('notifications_empty'),
            icon: Icons.notifications_off,
            title: 'Aucune notification',
            subtitle: 'Vous êtes à jour',
          ),
          NotificationsLoaded loaded => _NotificationsContent(state: loaded),
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _NotificationsContent extends StatefulWidget {
  const _NotificationsContent({required this.state});

  final NotificationsLoaded state;

  @override
  State<_NotificationsContent> createState() => _NotificationsContentState();
}

/// Facette sélectionnée : vit dans `NotificationsLoaded.facet` (#8357), pas
/// en état local — sa sélection redemande la liste au serveur filtrée par
/// `?type=`, pour qu'elle corresponde au même ensemble que le compteur
/// affiché sur la puce (`widget.state.typeCounts`, #8342). `widget.state
/// .notifications` est donc déjà la liste filtrée, plus de `.where` côté
/// client sur la seule page chargée (#8323).
class _NotificationsContentState extends State<_NotificationsContent> {
  final _scrollController = ScrollController();

  static const _facets = <(String, NotificationType?)>[
    ('Toutes', null),
    ('Rendez-vous', NotificationType.appointment),
    ('Documents', NotificationType.document),
    ('Paiements', NotificationType.payment),
    ('Autres', NotificationType.other),
  ];

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  /// Charge la page suivante quand le défilement approche du bas (#8323) :
  /// pagination à la demande plutôt que tout charger avant le premier
  /// rendu. Seuil de 200px avant le bas, même valeur que `documents_page.dart`.
  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 200) {
      context
          .read<NotificationsBloc>()
          .add(const NotificationsLoadMoreRequested());
    }
  }

  @override
  Widget build(BuildContext context) {
    final notifications = widget.state.notifications;
    final facet = widget.state.facet;
    if (notifications.isEmpty && facet == null) {
      return const NubiaEmptyState(
        key: Key('notifications_empty'),
        icon: Icons.notifications_off,
        title: 'Aucune notification',
        subtitle: 'Vous êtes à jour',
      );
    }
    // `notifications` est déjà la liste filtrée par le serveur (#8357,
    // `?type=`) : plus de `.where` côté client sur la seule page chargée.
    final rows = _groupedRows(notifications);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (label, type) in _facets)
                NubiaChip(
                  key: Key('notif_filter_${type?.name ?? 'all'}'),
                  label: label,
                  // Compteurs de facette sur la BOÎTE ENTIÈRE (#8342), pas
                  // les seules notifications déjà chargées en mémoire
                  // ([notifications], borné à une page depuis #8323) :
                  // `widget.state.total`/`typeCounts` reflètent le volume
                  // réel côté serveur plutôt que de grandir à chaque page
                  // chargée pendant le défilement.
                  count: type == null
                      ? widget.state.total ?? notifications.length
                      : widget.state.typeCounts[type] ?? 0,
                  selected: facet == type,
                  selectedBackground: NubiaColors.n900,
                  selectedForeground: Colors.white,
                  // Refait l'appel serveur filtré par `?type=` (#8357) au
                  // lieu d'un `setState` local : la liste ouverte doit
                  // parler du même ensemble que le compteur de la puce.
                  onTap: () => context
                      .read<NotificationsBloc>()
                      .add(NotificationFacetSelected(type)),
                ),
            ],
          ),
        ),
        Expanded(
          child: notifications.isEmpty
              ? NubiaEmptyState(
                  key: const Key('notifications_facet_empty'),
                  icon: Icons.notifications_off,
                  title: 'Aucune notification',
                  subtitle: 'Aucune notification dans « ${_facetLabel(facet!)} »',
                )
              : ListView(
                  key: const Key('notifications_list'),
                  controller: _scrollController,
                  children: [
                    ...rows,
                    if (widget.state.isLoadingMore)
                      const Padding(
                        key: Key('notifications_load_more'),
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Center(
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  /// Regroupe [visible] sous des en-têtes temporels (« Aujourd'hui »,
  /// « Cette semaine ») calculés côté client depuis `createdAt` — pas
  /// d'appel réseau supplémentaire. Un groupe vide ne rend aucun en-tête.
  List<Widget> _groupedRows(List<AppNotification> visible) {
    final today = DateTime.now();
    final todayItems = <AppNotification>[];
    final weekItems = <AppNotification>[];
    for (final notification in visible) {
      final createdAt = notification.createdAt;
      final isToday = createdAt.year == today.year &&
          createdAt.month == today.month &&
          createdAt.day == today.day;
      (isToday ? todayItems : weekItems).add(notification);
    }

    final rows = <Widget>[];
    void addGroup(Key key, String label, List<AppNotification> items) {
      if (items.isEmpty) return;
      rows.add(_NotificationGroupHeader(key: key, label: label));
      for (var i = 0; i < items.length; i++) {
        rows.add(_NotificationTile(notification: items[i]));
        if (i < items.length - 1) rows.add(const Divider(height: 1));
      }
    }

    addGroup(const Key('notif_group_today'), "Aujourd'hui", todayItems);
    addGroup(const Key('notif_group_week'), 'Cette semaine', weekItems);
    return rows;
  }
}

// ---------------------------------------------------------------------------

/// En-tête de section temporelle au-dessus d'un groupe de notifications
/// (maquette design-v2, écran Patient · Notifications).
class _NotificationGroupHeader extends StatelessWidget {
  const _NotificationGroupHeader({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: NubiaColors.n50,
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
      child: Text(
        label.toUpperCase(),
        style: const TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.5,
          color: NubiaColors.n400,
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Teintes de pastille hors palette [NubiaColors] (verbatim maquette design-v2,
/// écran Patient · Notifications) : violet pour les rendez-vous, bleu pour la
/// pharmacie. Les autres familles réutilisent les tokens [NubiaColors].
class _NotificationFamilyColors {
  static const violetBg = Color(0xFFEDE9FE);
  static const violetFg = Color(0xFF6D28D9);
  static const blueBg = Color(0xFFE0F2FE);
  static const blueFg = Color(0xFF0369A1);
}

class _NotificationTile extends StatelessWidget {
  const _NotificationTile({required this.notification});

  final AppNotification notification;

  @override
  Widget build(BuildContext context) {
    final (background, foreground) = _colorsFor(notification.type);
    final deepLink = notification.deepLink;
    final hasAction = deepLink != null && deepLink.isNotEmpty;
    final action = hasAction
        ? _actionFor(notification.type, notification.kind, notification.status)
        : null;
    return ListTile(
      key: Key('notif_${notification.id}'),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(_iconFor(notification.type), color: foreground, size: 20),
      ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              notification.title,
              style: TextStyle(
                fontWeight:
                    notification.read ? FontWeight.normal : FontWeight.bold,
              ),
            ),
          ),
          Text(
            NubiaDate.relative(notification.createdAt),
            style: TextStyle(
              fontSize: 11.5,
              color:
                  notification.read ? NubiaColors.n500 : NubiaColors.brand700,
              fontWeight:
                  notification.read ? FontWeight.normal : FontWeight.bold,
            ),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(notification.body),
          if (action != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: NubiaButton(
                key: Key('notif_action_${notification.id}'),
                label: action.label,
                icon: action.icon,
                size: NubiaButtonSize.sm,
                variant: action.variant,
                onPressed: () => _handleAction(context, deepLink!),
              ),
            ),
          ],
        ],
      ),
      onTap: () => context.read<NotificationsBloc>().add(
        NotificationMarkReadRequested(notification.id),
      ),
    );
  }

  void _handleAction(BuildContext context, String deepLink) {
    context.read<NotificationsBloc>().add(
      NotificationMarkReadRequested(notification.id),
    );
    final route = NotificationRouteResolver.resolve(deepLink: deepLink);
    if (route != null) context.go(route);
  }

  static IconData _iconFor(NotificationType type) {
    return switch (type) {
      NotificationType.appointment => Icons.event_outlined,
      NotificationType.message => Icons.chat_bubble_outline,
      NotificationType.document => Icons.folder_outlined,
      NotificationType.payment => Icons.receipt_outlined,
      NotificationType.other => Icons.notifications_outlined,
    };
  }

  /// Bouton d'action sous le corps de la notification (maquette design-v2) :
  /// libellé + icône par famille, primaire pour la pharmacie (`other`,
  /// commandes click-and-collect), secondaire pour les autres.
  ///
  /// Les devis d'officine (`kind` préfixé `pharmacy_quote_`) partagent le
  /// bucket [NotificationType.payment] avec les devis dentaires (#6580) —
  /// distingués ici par `kind` pour pointer vers le bon écran/libellé
  /// (« Voir le devis » → `/pharmacy/quotes`, pas « Voir la facture » →
  /// `/financial`).
  static ({String label, IconData icon, NubiaButtonVariant variant}) _actionFor(
    NotificationType type,
    String? kind,
    String? status,
  ) {
    // Demande d'avis post-consultation (#6624) : partage le bucket
    // NotificationType.message (cf. NotificationDto._parseType) avec les
    // messages, distinguée ici par `kind` pour pointer vers le formulaire de
    // saisie plutôt que la messagerie.
    if (kind == 'review_request') {
      return (
        label: 'Donner mon avis',
        icon: Icons.rate_review_outlined,
        variant: NubiaButtonVariant.primary,
      );
    }
    // Visites à domicile (#7038, #6918) : partagent le bucket
    // NotificationType.appointment avec les rendez-vous (cf.
    // NotificationDto._parseType), distinguées ici par `kind` pour ne pas
    // annoncer « Voir le rendez-vous » alors que le deep_link
    // (`/home-care/:id`, cf. `derive_deep_link`) ouvre une visite de soins à
    // domicile. `visit_request_expired` (#6918) pointe vers la même route
    // que `visit_status_changed` (demande consultable même `expired`,
    // cf. `derive_deep_link`) : même libellé.
    if (kind == 'visit_status_changed' || kind == 'visit_request_expired') {
      return (
        label: 'Voir la visite',
        icon: Icons.medical_services_outlined,
        variant: NubiaButtonVariant.secondary,
      );
    }
    if (kind != null &&
        (kind.startsWith('pharmacy_quote') ||
            kind == 'quote_received' ||
            kind == 'quote_relance')) {
      return (
        label: 'Voir le devis',
        icon: Icons.receipt_long_outlined,
        variant: NubiaButtonVariant.secondary,
      );
    }
    return switch (type) {
      NotificationType.other => _orderActionFor(kind, status),
      NotificationType.message => (
          label: 'Répondre',
          icon: Icons.reply,
          variant: NubiaButtonVariant.secondary,
        ),
      NotificationType.appointment => (
          label: 'Voir le rendez-vous',
          icon: Icons.event_available,
          variant: NubiaButtonVariant.secondary,
        ),
      NotificationType.document => (
          label: 'Voir le document',
          icon: Icons.folder_outlined,
          variant: NubiaButtonVariant.secondary,
        ),
      NotificationType.payment => (
          label: 'Voir la facture',
          icon: Icons.receipt_outlined,
          variant: NubiaButtonVariant.secondary,
        ),
    };
  }

  /// Action des notifications de commande pharmacie (`order_received`,
  /// `order_status_changed`, + kinds legacy `pharmacy_order_*` qui encodent
  /// le statut dans le `kind` lui-même) — #6610 : le code de retrait
  /// (`pickup_qr_image`) n'existe que pour une commande `ready`
  /// (`qa/route-manifest.md`), donc « Afficher mon code » ne doit s'afficher
  /// que dans ce cas précis, jamais pour une commande pas encore prête ou
  /// déjà retirée/annulée.
  static ({String label, IconData icon, NubiaButtonVariant variant})
      _orderActionFor(String? kind, String? status) {
    final effectiveStatus = switch (kind) {
      'pharmacy_order_preparing' => 'preparing',
      'pharmacy_order_ready' => 'ready',
      'pharmacy_order_picked_up' => 'picked_up',
      _ => status,
    };
    return switch (effectiveStatus) {
      'ready' => (
          label: 'Afficher mon code',
          icon: Icons.qr_code_2,
          variant: NubiaButtonVariant.primary,
        ),
      'picked_up' || 'cancelled' || 'rejected' => (
          label: 'Voir la commande',
          icon: Icons.receipt_long_outlined,
          variant: NubiaButtonVariant.secondary,
        ),
      _ => (
          label: 'Suivre ma commande',
          icon: Icons.local_shipping_outlined,
          variant: NubiaButtonVariant.secondary,
        ),
    };
  }

  /// Pastille (fond, icône) par famille de notification (maquette design-v2).
  static (Color background, Color foreground) _colorsFor(
    NotificationType type,
  ) {
    return switch (type) {
      NotificationType.appointment => (
        _NotificationFamilyColors.violetBg,
        _NotificationFamilyColors.violetFg,
      ),
      NotificationType.message => (NubiaColors.infoBg, NubiaColors.infoFg),
      NotificationType.document => (NubiaColors.brand50, NubiaColors.brand700),
      NotificationType.payment => (
        NubiaColors.warningBg,
        NubiaColors.warningFg,
      ),
      NotificationType.other => (
        _NotificationFamilyColors.blueBg,
        _NotificationFamilyColors.blueFg,
      ),
    };
  }
}
