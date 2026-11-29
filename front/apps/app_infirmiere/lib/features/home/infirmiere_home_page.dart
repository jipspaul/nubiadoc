import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:nubia_design_system/nubia_design_system.dart';

import '../../infirmiere_config.dart';
import '../../router/app_router.dart';
import '../../session/infirmiere_auth_cubit.dart';
import '../notifications/notifications_bloc.dart';
import '../notifications/notifications_event.dart';
import '../notifications/notifications_panel.dart';
import '../notifications/notifications_state.dart';
import '../nurse/home_care_acts.dart';
import '../nurse/nurse_cubit.dart';

/// Index de l'onglet Offres dans [_HomeScaffoldState._tab] — cible du
/// deep-link local depuis une notification (#6266).
const _offersTabIndex = 1;

/// Index de l'onglet Ma visite — cible de la bascule auto après acceptation
/// d'une offre (#7026) : sans ça, l'infirmière n'a aucun retour visible.
const _visitTabIndex = 2;

/// Accueil infirmière : 3 onglets (Disponibilité, Offres, Ma visite).
class InfirmiereHomePage extends StatelessWidget {
  const InfirmiereHomePage({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiBlocProvider(
      providers: [
        BlocProvider<NurseCubit>(
          create: (_) => GetIt.instance<NurseCubit>()..loadHome(),
        ),
        BlocProvider<NotificationsBloc>(
          create: (_) => GetIt.instance<NotificationsBloc>()
            ..add(const NotificationsLoadRequested()),
        ),
      ],
      child: const _HomeScaffold(),
    );
  }
}

class _HomeScaffold extends StatefulWidget {
  const _HomeScaffold();

  @override
  State<_HomeScaffold> createState() => _HomeScaffoldState();
}

class _HomeScaffoldState extends State<_HomeScaffold> {
  int _tab = 0;

  Future<void> _openNotifications(BuildContext context) async {
    final notificationsBloc = context.read<NotificationsBloc>();
    final goToOffers = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => BlocProvider.value(
        value: notificationsBloc,
        child: NurseNotificationsPanel(
          onNotificationTap: () => Navigator.of(sheetContext).pop(true),
        ),
      ),
    );
    if (goToOffers == true && mounted) {
      setState(() => _tab = _offersTabIndex);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(InfirmiereConfig.appTitle),
        actions: [
          BlocSelector<NotificationsBloc, NotificationsState, bool>(
            selector: (s) => s is NotificationsLoaded && s.unreadCount > 0,
            builder: (context, hasUnread) => IconButton(
              key: const Key('header_action_notifications'),
              tooltip: 'Notifications',
              icon: Badge(
                key: const Key('header_notification_badge'),
                isLabelVisible: hasUnread,
                child: const Icon(Icons.notifications_outlined),
              ),
              onPressed: () => _openNotifications(context),
            ),
          ),
          IconButton(
            key: const Key('notification_prefs_button'),
            tooltip: 'Préférences de notifications',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () =>
                context.go(AppRouter.notificationPreferences),
          ),
          IconButton(
            tooltip: 'Se déconnecter',
            icon: const Icon(Icons.logout),
            onPressed: () => context.read<InfirmiereAuthCubit>().signOut(),
          ),
        ],
      ),
      body: BlocConsumer<NurseCubit, NurseState>(
        listener: (context, state) {
          if (state.error != null) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(state.error!)),
            );
          }
        },
        builder: (context, state) => IndexedStack(
          index: _tab,
          children: [
            _AvailabilityTab(state: state),
            _OffersTab(
              state: state,
              onAccepted: () {
                if (!mounted) return;
                setState(() => _tab = _visitTabIndex);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                        'Offre acceptée — direction « Ma visite ».'),
                  ),
                );
              },
            ),
            _VisitTab(state: state),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
              icon: Icon(Icons.toggle_on_outlined), label: 'Disponibilité'),
          NavigationDestination(
              icon: Icon(Icons.inbox_outlined), label: 'Offres'),
          NavigationDestination(
              icon: Icon(Icons.directions_walk_outlined), label: 'Ma visite'),
        ],
      ),
    );
  }
}

class _AvailabilityTab extends StatelessWidget {
  const _AvailabilityTab({required this.state});
  final NurseState state;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Disponibilité',
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            switch (state.online) {
              true =>
                'Vous êtes EN LIGNE — vous recevez les demandes de visite proches.',
              false =>
                'Vous êtes hors ligne. Passez en ligne pour recevoir des demandes.',
              null =>
                'Disponibilité indisponible — impossible de joindre le serveur.',
            },
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          SwitchListTile(
            key: const Key('availability_switch'),
            title: const Text('En ligne'),
            subtitle: state.togglingOnline
                ? const Text('Mise à jour en cours…')
                : null,
            value: state.online ?? false,
            onChanged: state.online == null || state.togglingOnline
                ? null
                : (v) => context.read<NurseCubit>().setOnline(v),
          ),
          // Sans chemin de reprise explicite, un échec réseau au montage
          // grise la bascule « En ligne » définitivement : ni changement
          // d'onglet, ni pull-to-refresh, ni retour réseau ne redéclenchent
          // [NurseCubit.loadProfile] (#8145).
          if (state.online == null && !state.profileLoading) ...[
            const SizedBox(height: 16),
            NubiaButton(
              label: 'Réessayer',
              onPressed: () => context.read<NurseCubit>().loadProfile(),
            ),
          ],
          // Le rayon et le référencement filtrent désormais l'annuaire
          // patient en plus du fan-out d'offres (#6776) : sans ces contrôles,
          // l'infirmière restait figée à 20 km et visible dans l'annuaire,
          // sans aucun moyen d'agir depuis l'app (#8374).
          if (state.serviceRadiusM != null) ...[
            const SizedBox(height: 24),
            Text('Rayon d\'intervention',
                style: Theme.of(context).textTheme.titleMedium),
            _ServiceRadiusSlider(
              serviceRadiusM: state.serviceRadiusM!,
              enabled: !state.savingSettings,
            ),
          ],
          if (state.isListed != null) ...[
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('is_listed_switch'),
              title: const Text('Référencement dans l\'annuaire'),
              subtitle:
                  const Text('Visible par les patients cherchant une infirmière.'),
              value: state.isListed!,
              onChanged: state.savingSettings
                  ? null
                  : (v) => context.read<NurseCubit>().setListed(v),
            ),
          ],
        ],
      ),
    );
  }
}

/// Curseur de rayon d'intervention (km) : l'affichage suit le glissement en
/// local, mais l'écriture serveur (`setServiceRadius`, #8374) ne part qu'au
/// relâchement du geste — un seul `PATCH /nurse/availability` par geste au
/// lieu d'un par cran traversé (49 crans possibles) (#8428).
class _ServiceRadiusSlider extends StatefulWidget {
  const _ServiceRadiusSlider({
    required this.serviceRadiusM,
    required this.enabled,
  });

  final int serviceRadiusM;
  final bool enabled;

  @override
  State<_ServiceRadiusSlider> createState() => _ServiceRadiusSliderState();
}

class _ServiceRadiusSliderState extends State<_ServiceRadiusSlider> {
  /// Valeur affichée pendant le glissement, tant que le serveur n'a pas
  /// confirmé la nouvelle valeur — `null` quand on suit [widget.serviceRadiusM].
  double? _dragValueKm;

  @override
  void didUpdateWidget(_ServiceRadiusSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.serviceRadiusM != oldWidget.serviceRadiusM) {
      _dragValueKm = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final km =
        _dragValueKm ?? (widget.serviceRadiusM / 1000).clamp(1, 50);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('${km.round()} km',
            style: Theme.of(context).textTheme.bodyMedium),
        NubiaSlider(
          key: const Key('service_radius_slider'),
          value: km,
          min: 1,
          max: 50,
          divisions: 49,
          semanticLabel: 'Rayon d\'intervention',
          semanticFormatterCallback: (v) =>
              '${v.round()} kilomètre${v.round() > 1 ? 's' : ''}',
          onChanged: widget.enabled
              ? (v) => setState(() => _dragValueKm = v)
              : null,
          onChangeEnd: widget.enabled
              ? (v) {
                  setState(() => _dragValueKm = v);
                  context
                      .read<NurseCubit>()
                      .setServiceRadius((v * 1000).round());
                }
              : null,
        ),
      ],
    );
  }
}

class _OffersTab extends StatelessWidget {
  const _OffersTab({required this.state, required this.onAccepted});
  final NurseState state;

  /// Appelé après un succès serveur de [NurseCubit.accept] — bascule
  /// l'onglet et affiche une confirmation (#7026).
  final VoidCallback onAccepted;

  @override
  Widget build(BuildContext context) {
    if (state.offers.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => context.read<NurseCubit>().loadOffers(),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: const [
            SizedBox(height: 120),
            NubiaEmptyState(
              icon: Icons.inbox_outlined,
              title: 'Aucune offre',
              subtitle: 'Les demandes de visite proches apparaîtront ici.',
            ),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => context.read<NurseCubit>().loadOffers(),
      child: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: state.offers.length,
        separatorBuilder: (_, __) => const SizedBox(height: 12),
        itemBuilder: (context, i) {
          final o = state.offers[i];
          return Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(o.patientDisplayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleMedium),
                      ),
                      Text(
                        NubiaMoney.formatCents(o.estimatedPriceCents),
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(o.requestedActs.map(homeCareActLabel).join(' · ')),
                  Text('${o.address['city'] ?? ''} ${o.address['postal_code'] ?? ''}',
                      style: Theme.of(context).textTheme.bodySmall),
                  if (o.notes != null && o.notes!.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      o.notes!,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            fontStyle: FontStyle.italic,
                          ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: NubiaButton(
                          label: 'Accepter',
                          isLoading: state.loading,
                          onPressed: () async {
                            final ok =
                                await context.read<NurseCubit>().accept(o);
                            if (ok) onAccepted();
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () =>
                            context.read<NurseCubit>().decline(o),
                        child: const Text('Passer'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _VisitTab extends StatelessWidget {
  const _VisitTab({required this.state});
  final NurseState state;

  /// Variantes sémantiques par statut — miroir de `_statusVariants`
  /// (`app_patient/.../home_care_tracking_page.dart:30-38`).
  static const _statusVariants = {
    'accepted': StatusPillVariant.progress,
    'en_route': StatusPillVariant.progress,
    'arrived': StatusPillVariant.progress,
    'done': StatusPillVariant.success,
  };

  @override
  Widget build(BuildContext context) {
    final v = state.activeVisit;
    if (v == null) {
      // Tant que le chargement n'a pas abouti, `activeVisit == null` ne veut
      // encore rien dire : afficher l'état vide ici serait mentir sur l'état
      // serveur réel et masquerait les 3 transitions de la visite (#8147).
      if (state.visitLoading) {
        return const Center(child: CircularProgressIndicator());
      }
      if (state.error != null) {
        return NubiaEmptyState(
          icon: Icons.error_outline,
          title: 'Impossible de charger votre visite',
          subtitle: state.error,
          action: NubiaButton(
            label: 'Réessayer',
            onPressed: () => context.read<NurseCubit>().loadActiveVisit(),
          ),
        );
      }
      return const NubiaEmptyState(
        icon: Icons.directions_walk_outlined,
        title: 'Aucune visite en cours',
        subtitle: 'Acceptez une offre pour démarrer une visite.',
      );
    }
    final (label, action) = switch (v.status) {
      'accepted' => ('Je pars', 'en-route'),
      'en_route' => ('Je suis arrivé·e', 'arrived'),
      'arrived' => ('Visite terminée', 'done'),
      _ => (null as String?, null as String?),
    };
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(v.patientDisplayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 4),
          Text(v.requestedActs.map(homeCareActLabel).join(' · ')),
          Text('${v.address['line1'] ?? ''}, ${v.address['city'] ?? ''}'),
          const SizedBox(height: 8),
          StatusPill(
            label: 'Statut : ${visitStatusLabel(v.status)}',
            variant: _statusVariants[v.status] ?? StatusPillVariant.neutral,
          ),
          const Spacer(),
          if (label != null && action != null)
            NubiaButton(
              label: label,
              isLoading: state.loading,
              onPressed: () => context.read<NurseCubit>().transition(action),
            ),
        ],
      ),
    );
  }
}
