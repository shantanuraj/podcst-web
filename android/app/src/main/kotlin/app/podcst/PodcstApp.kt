package app.podcst

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.NavigationRailItemDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfo
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteDefaults
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffoldDefaults
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteType
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.navigation3.rememberViewModelStoreNavEntryDecorator
import androidx.navigation3.runtime.NavKey
import androidx.navigation3.runtime.entryProvider
import androidx.navigation3.runtime.rememberSaveableStateHolderNavEntryDecorator
import androidx.navigation3.ui.NavDisplay
import app.podcst.designsystem.Format
import app.podcst.designsystem.LocalToaster
import app.podcst.designsystem.Podcst
import app.podcst.designsystem.PodcstIcons
import app.podcst.designsystem.R as DesignR
import app.podcst.designsystem.ToastAction
import app.podcst.designsystem.ToastHost
import app.podcst.designsystem.ToastMessage
import app.podcst.designsystem.Toaster
import app.podcst.destinations.AddToListSheet
import app.podcst.destinations.Onboarding
import app.podcst.destinations.SignIn
import app.podcst.destinations.discoverEntries
import app.podcst.destinations.libraryEntries
import app.podcst.destinations.podcastEntries
import app.podcst.destinations.playerEntries
import app.podcst.destinations.settingsEntries
import app.podcst.feature.player.ClipEndSheet
import app.podcst.feature.player.MiniPlayer
import app.podcst.feature.player.NowPlayingScreen
import app.podcst.feature.player.PlayerViewModel
import app.podcst.feature.player.ShareRequest
import app.podcst.feature.player.ShareSheet
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import app.podcst.model.Episode

@Composable
fun PodcstApp(graph: AppGraph) {
    val onboarded by graph.preferences.onboarded.collectAsStateWithLifecycle(initialValue = null)
    Box(Modifier.fillMaxSize().background(Podcst.colors.paper)) {
        when (onboarded) {
            null -> Unit
            false -> Onboarding(graph)
            true -> Shell(graph)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Shell(graph: AppGraph) {
    val context = LocalContext.current
    val navigator = rememberNavigator()
    val toaster = remember { Toaster() }
    var listTarget by remember { mutableStateOf<Episode?>(null) }
    var shareRequest by remember { mutableStateOf<ShareRequest?>(null) }
    var recoveryChoice by remember { mutableStateOf<app.podcst.playback.PlaybackRecovery?>(null) }
    var recovering by remember { mutableStateOf(false) }
    val share: (ShareRequest) -> Unit = { shareRequest = it }
    val actions = rememberEpisodeActions(graph, navigator, toaster, chooseList = { listTarget = it }, share = share)
    val player: PlayerViewModel = viewModel { PlayerViewModel(graph.playback, graph.stars, graph.downloads, graph.progress, graph.library) }
    val playerState by player.state.collectAsStateWithLifecycle()
    val durableStatus by graph.scopes.durable.status.collectAsStateWithLifecycle()
    val updateRequired by graph.api.updateRequired.collectAsStateWithLifecycle()
    val session by graph.session.session.collectAsStateWithLifecycle()
    val deletions by graph.deletion.records.collectAsStateWithLifecycle()
    val deleting = remember(session.user, deletions) { session.user?.let { graph.deletion.blocked(it.id) } == true }
    val unresolved by graph.retained.count.collectAsStateWithLifecycle(0)
    val openPodcast: (Episode) -> Unit = { navigator.podcast(it.podcast) }
    val stop = {
        val state = graph.playback.state.value
        val saved = Format.clock(state.position)
        val left = state.queue.upNext.size
        navigator.nowPlaying = false
        graph.playback.stop()
        toaster.show(
            ToastMessage(
                context.getString(R.string.playback_stopped),
                context.getString(R.string.saved_at, saved, left),
                actions = listOf(ToastAction(context.getString(R.string.undo)) { graph.playback.reopen() }),
            ),
        )
    }

    BackHandler(enabled = navigator.nowPlaying || navigator.signIn) { navigator.back() }

    val handler = remember(graph) { IncomingHandler(context, graph) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(graph, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            graph.incoming.collectLatest { incoming ->
                graph.incoming.resetReplayCache()
                handler.handle(incoming, navigator, toaster)
            }
        }
    }

    CompositionLocalProvider(LocalToaster provides toaster) {
        Box(Modifier.fillMaxSize().background(Podcst.colors.paper)) {
            val typing = WindowInsets.isImeVisible
            val nowPlaying = navigator.nowPlaying && playerState.episode != null
            Navigation(navigator, typing) {
                Box(Modifier.fillMaxSize().navigationBarsPadding()) {
                    Column(Modifier.fillMaxSize()) {
                        when (val shown = notice(updateRequired != null, session, deleting)) {
                            Notice.Update -> NoticeRow(stringResource(R.string.update_required), stringResource(R.string.update)) { context.openStore() }
                            is Notice.SignIn -> NoticeRow(stringResource(DesignR.string.signed_out_detail, shown.email), stringResource(DesignR.string.sign_in_again)) { navigator.signIn = true }
                            null -> Unit
                        }
                        if (unresolved > 0) {
                            androidx.compose.material3.TextButton(onClick = { graph.scope.launch { runCatching { graph.retained.resolve() } } }) {
                                Text("$unresolved local items need identity verification — Resolve")
                            }
                        }
                        if (durableStatus.pending || durableStatus.error != null) {
                            androidx.compose.material3.TextButton(onClick = {
                                graph.scope.launch {
                                    if (durableStatus.blocked) {
                                        runCatching { graph.playback.prepareSyncedVersion(graph.recovery) }
                                            .onSuccess { recoveryChoice = it }
                                            .onFailure { toaster.show(it.message ?: "Unable to check the synced version") }
                                    } else {
                                        graph.progress.sync()
                                        runCatching { graph.library.retryImports(); graph.library.refresh() }
                                    }
                                }
                            }) { Text(durableStatus.error ?: "Changes saved on this device — sync pending") }
                        }
                        Box(Modifier.weight(1f).fillMaxWidth().imePadding()) {
                            NavDisplay(
                                backStack = navigator.stack,
                                onBack = { navigator.back() },
                                entryDecorators = listOf(
                                    rememberSaveableStateHolderNavEntryDecorator(),
                                    rememberViewModelStoreNavEntryDecorator(),
                                ),
                                entryProvider = entryProvider<NavKey> {
                                    discoverEntries(graph, navigator, actions)
                                    podcastEntries(graph, navigator, actions, share)
                                    libraryEntries(graph, navigator, actions)
                                    playerEntries(graph, navigator, actions, player)
                                    settingsEntries(graph, navigator)
                                },
                            )
                        }
                        AnimatedVisibility(playerState.player.active && !typing) {
                            MiniPlayer(
                                playerState,
                                actions,
                                onOpen = { navigator.nowPlaying = true },
                                onToggle = player::toggle,
                                onNext = player::next,
                                onPrevious = player::previous,
                                onStop = stop,
                            )
                        }
                    }
                    if (!nowPlaying) {
                        ToastHost(
                            toaster,
                            Modifier.align(Alignment.BottomCenter).imePadding()
                                .padding(bottom = if (playerState.player.active && !typing) 80.dp else 16.dp),
                        )
                    }
                }
            }
            AnimatedVisibility(
                nowPlaying,
                enter = slideInVertically(tween(320)) { it } + fadeIn(),
                exit = slideOutVertically(tween(260)) { it } + fadeOut(),
            ) {
                NowPlayingScreen(playerState, player, actions, onDismiss = { navigator.nowPlaying = false }, onStop = stop, onOpenPodcast = openPodcast, onShare = share)
            }
            if (nowPlaying) {
                ToastHost(toaster, Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 72.dp))
            }
            recoveryChoice?.let { choice ->
                androidx.compose.material3.AlertDialog(
                    onDismissRequest = { if (!recovering) recoveryChoice = null },
                    title = { Text("Use synced version?") },
                    text = { Text("Replace unsynced listening positions and subscription changes on this device with the current versions from your account. Imported feed sources are kept.") },
                    confirmButton = {
                        androidx.compose.material3.TextButton(enabled = !recovering, onClick = {
                            recovering = true
                            graph.scope.launch {
                                try {
                                    graph.playback.useSyncedVersion(graph.recovery, choice)
                                    recoveryChoice = null
                                    graph.progress.sync()
                                    runCatching { graph.library.refresh() }
                                } catch (failure: Exception) {
                                    toaster.show(failure.message ?: "Unable to use the synced version")
                                    recoveryChoice = null
                                } finally { recovering = false }
                            }
                        }) { Text("Use synced version") }
                    },
                    dismissButton = {
                        androidx.compose.material3.TextButton(enabled = !recovering, onClick = { recoveryChoice = null }) { Text("Cancel") }
                    },
                )
            }
            ClipEndSheet(playerState, player)
            shareRequest?.let { request ->
                ShareSheet(request, playerState, graph.preview, onPause = graph.playback::pause, onDismiss = { shareRequest = null })
            }
            listTarget?.let { episode -> AddToListSheet(graph, episode, onDismiss = { listTarget = null }) }
            if (navigator.signIn) SignIn(graph, onDismiss = { navigator.signIn = false })
        }
    }
}

@Composable
private fun NoticeRow(message: String, action: String, onAction: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(start = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(message, Modifier.weight(1f))
        androidx.compose.material3.TextButton(onClick = onAction) { Text(action) }
    }
}

private fun Context.openStore() {
    fun open(link: String) = startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    try { open("market://details?id=$packageName") } catch (_: ActivityNotFoundException) { open("https://play.google.com/store/apps/details?id=$packageName") }
}

@Composable
private fun Navigation(navigator: Navigator, typing: Boolean, content: @Composable () -> Unit) {
    val colors = Podcst.colors
    val adaptiveType = NavigationSuiteScaffoldDefaults.calculateFromAdaptiveInfo(currentWindowAdaptiveInfo())
    val itemColors = NavigationSuiteDefaults.itemColors(
        navigationBarItemColors = NavigationBarItemDefaults.colors(
            selectedIconColor = colors.accent,
            selectedTextColor = colors.ink,
            indicatorColor = colors.accentSubtle,
            unselectedIconColor = colors.secondary,
            unselectedTextColor = colors.secondary,
        ),
        navigationRailItemColors = NavigationRailItemDefaults.colors(
            selectedIconColor = colors.accent,
            selectedTextColor = colors.ink,
            indicatorColor = colors.accentSubtle,
            unselectedIconColor = colors.secondary,
            unselectedTextColor = colors.secondary,
        ),
    )
    NavigationSuiteScaffold(
        layoutType = if (typing && adaptiveType == NavigationSuiteType.NavigationBar) NavigationSuiteType.None else adaptiveType,
        containerColor = colors.paper,
        contentColor = colors.ink,
        navigationSuiteColors = NavigationSuiteDefaults.colors(
            navigationBarContainerColor = colors.navigation,
            navigationBarContentColor = colors.secondary,
            navigationRailContainerColor = colors.navigation,
            navigationRailContentColor = colors.secondary,
        ),
        navigationSuiteItems = {
            Tab.entries.forEach { tab ->
                val selected = navigator.tab == tab
                item(
                    selected = selected,
                    onClick = { navigator.select(tab) },
                    icon = { Icon(tab.icon, null, Modifier.size(22.dp)) },
                    label = { Text(stringResource(tab.label), style = if (selected) Podcst.type.navigation.copy(fontWeight = androidx.compose.ui.text.font.FontWeight.SemiBold) else Podcst.type.navigation) },
                    colors = itemColors,
                )
            }
        },
        content = content,
    )
}

private val Tab.icon
    get() = when (this) {
        Tab.Discover -> PodcstIcons.Discover
        Tab.Library -> PodcstIcons.Library
        Tab.Queue -> PodcstIcons.Queue
    }

private val Tab.label
    get() = when (this) {
        Tab.Discover -> R.string.discover
        Tab.Library -> R.string.library
        Tab.Queue -> R.string.queue
    }
